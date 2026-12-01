#!/usr/bin/env bash
# fm-worker-account-floor.sh - move this home's running Claude ships and
# scouts to another Claude login when the one they run on falls to the usage
# floor, so work does not stall on an exhausted login.
#
# Usage:
#   fm-worker-account-floor.sh tick
#   fm-worker-account-floor.sh sweep     (internal: the detached move pass)
#
# Opt-in per home: config/worker-claude-accounts, in the config/claude-accounts
# format (bin/fm-worker-account-lib.sh), names the logins a worker may be moved
# to. Absent, tick exits after its file tests and nothing here runs. Spawn
# never reads the list: a fresh launch keeps the pin or the --account chosen
# at intake, and only the floor moves a worker. docs/configuration.md "Worker
# account floor" owns the operator-facing contract.
#
# tick is what bin/fm-watch.sh runs every check interval. It collects the
# outcome lines detached sweeps published (state/.worker-account-floor-report-*),
# records them as one `check worker-account-floor` wake before it removes the
# reports, and prints them for the watcher to ring; when the wake cannot be
# recorded it removes and prints nothing, so the next tick retries. It then
# starts a sweep, detached in its own process group with stdio closed so no
# watcher budget can cut a relaunch short, when the list is declared, no sweep
# holds state/.worker-account-floor.lock, and the last sweep started
# FM_WORKER_ACCOUNT_FLOOR_INTERVAL seconds ago or more (default 600; at the
# Nov 23 2026 burn of about 1% left an hour, and a few percent an hour under
# heavy load, ten minutes moves a worker well before its login reaches 0%).
#
# sweep holds the lock for its whole pass (held: it exits) and acts only on
# this home's own direct reports, the state/<id>.meta records of this home,
# never another home's. A task is a candidate when it is a ship or scout, its
# harness is claude, it is local (no remote_host=), its recorded account= is an
# entry of the list, it is not parked on review (state/<id>.review-park), the
# newest event it declared is not done: or failed: (a finished worker spends
# nothing until steered, and a relaunch would only re-report it), and the floor
# has not moved it in the last FM_WORKER_ACCOUNT_FLOOR_COOLDOWN seconds
# (default 3600, an honest guess: long enough that a reading that wobbles
# around the floor cannot bounce a worker between logins, short enough that a
# second login draining the same day still moves it). With no candidate the
# sweep makes no quota read.
#
# One read (bin/fm-claude-account-quota.sh --workers --all-scopes) measures
# every list entry. A candidate is due when its account's least scope reads at
# or under FM_CLAUDE_ACCOUNT_FLOOR percent left (10, the captain's rule);
# an unread account is never due, because uncertainty is not a reading. A
# target is an entry reading above the floor on every scope, most left first,
# list order on ties, that passes the same sign-in check a launch runs
# (fm_worker_account_check), checked at most once per sweep; every due worker
# goes to the first target that passes.
#
# A due worker moves only between steps: the backend must classify it idle
# (fm_busy_classify_meta) and its steering inbox must hold no waiting message;
# otherwise it waits, silently, for a later sweep. The move record
# state/<id>.account-floor (moved_at, from, to) is written before the relaunch,
# so a sweep that dies mid-relaunch never relaunches the task again inside the
# cooldown. The move is bin/fm-control.sh <id> relaunch --account <target>
# --note-file, bounded by FM_WORKER_ACCOUNT_FLOOR_ACTION_SECS (default 900, a
# hang backstop above fm-control's own bounded waits): the same worktree,
# branch, harness, model, and effort, a fresh conversation, and a note telling
# the worker why it moved and to continue from its records. fm-control refuses
# before stopping the old agent when the target no longer passes its checks.
#
# Each move publishes one line: "moved <id> from <a> (N% left) to <b> (M% left)"
# or "could not move <id> from <a> to <b>: <first error line>". When due
# workers exist and no entry clears the floor, nothing is relaunched and one
# line names every entry's reading: "no Claude login clears the N% floor for
# <ids>: <readings>". It is published once per distinct set of waiting
# workers (state/.worker-account-floor-none), and again after a sweep finds a
# target or no due worker. A malformed list or a failed quota read publishes
# its error once per distinct error (state/.worker-account-floor-error) until
# a read succeeds.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"

# The lifecycle owner this script drives; the override exists for tests.
CONTROL_BIN="${FM_WORKER_ACCOUNT_FLOOR_CONTROL_BIN:-$SCRIPT_DIR/fm-control.sh}"
INTERVAL=${FM_WORKER_ACCOUNT_FLOOR_INTERVAL:-600}
COOLDOWN=${FM_WORKER_ACCOUNT_FLOOR_COOLDOWN:-3600}
ACTION_SECS=${FM_WORKER_ACCOUNT_FLOOR_ACTION_SECS:-900}
for v in "$INTERVAL" "$COOLDOWN" "$ACTION_SECS" "$FM_CLAUDE_ACCOUNT_FLOOR"; do
  case "$v" in ''|*[!0-9]*) printf 'fm-worker-account-floor: timing and floor overrides must be whole numbers\n' >&2; exit 2 ;; esac
done

LIST=worker-claude-accounts
LOCK="$STATE/.worker-account-floor.lock"
LAST="$STATE/.worker-account-floor-last"
NONE_MARK="$STATE/.worker-account-floor-none"
ERROR_MARK="$STATE/.worker-account-floor-error"

usage() { sed -n '2,/^set -u$/s/^# \{0,1\}//p' "$0"; }

LOCK_HELD=0
FLOOR_TMP=
cleanup() {
  [ "$LOCK_HELD" = 0 ] || fm_lock_release "$LOCK" || true
  [ -z "$FLOOR_TMP" ] || rm -rf -- "$FLOOR_TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Publishes one outcome line for the next tick to report.
report_write() {  # <line>
  local tmp
  tmp=$(mktemp "$STATE/.worker-account-floor-tmp.XXXXXX") || return 1
  if ! { printf '%s\n' "$1" > "$tmp" && mv -f -- "$tmp" "$STATE/.worker-account-floor-report-$(date +%s)-$$-$RANDOM"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Prints the file's one line, or nothing.
mark_read() { cat "$1" 2>/dev/null || true; }
mark_write() {  # <file> <line>
  local tmp
  tmp=$(mktemp "$STATE/.worker-account-floor-tmp.XXXXXX") || return 1
  if ! { printf '%s\n' "$2" > "$tmp" && mv -f -- "$tmp" "$1"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Publishes an error line once per distinct error; a clean read clears it.
report_error_once() {  # <line>
  [ "$(mark_read "$ERROR_MARK")" = "$1" ] && return 0
  report_write "$1" && mark_write "$ERROR_MARK" "$1"
}

age_secs() {  # <file> -> seconds since its mtime, or a huge number when absent
  local m
  m=$(stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null) || { echo 999999999; return 0; }
  echo $(( $(date +%s) - m ))
}

cmd_tick() {
  local reports=() rec lines='' line
  for rec in "$STATE"/.worker-account-floor-report-*; do
    [ -f "$rec" ] || continue
    reports+=("$rec")
    line=$(cat "$rec" 2>/dev/null) || continue
    [ -z "$line" ] || lines=${lines:+$lines$'\n'}$line
  done
  if [ -n "$lines" ]; then
    if fm_wake_append check worker-account-floor "check: worker-account-floor: $(printf '%s\n' "$lines" | paste -sd ';' - | sed 's/;/; /g')"; then
      rm -f -- "${reports[@]}"
      printf '%s\n' "$lines"
    fi
  elif [ "${#reports[@]}" -gt 0 ]; then
    rm -f -- "${reports[@]}"
  fi
  [ -e "$CONFIG/$LIST" ] || [ -L "$CONFIG/$LIST" ] || return 0
  [ "$(age_secs "$LAST")" -ge "$INTERVAL" ] || return 0
  fm_lock_try_acquire "$LOCK" || return 0
  fm_lock_release "$LOCK" || true
  : > "$LAST" || return 0
  ( set -m 2>/dev/null || true
    nohup "$0" sweep </dev/null >/dev/null 2>&1 & )
}

# A candidate's recorded account, or nothing when the task is not one.
candidate_account() {  # <id> <listed>
  local id=$1 listed=$2 meta account kind last verb moved
  meta="$STATE/$id.meta"
  kind=$(fm_meta_get "$meta" kind)
  case "$kind" in ship|scout) ;; *) return 1 ;; esac
  [ "$(fm_meta_get "$meta" harness)" = claude ] || return 1
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || return 1
  [ ! -e "$STATE/$id.review-park" ] || return 1
  account=$(fm_meta_get "$meta" account)
  fm_worker_account_declared "$account" "$listed" || return 1
  last=$(last_crew_status_line "$STATE/$id.status")
  verb=$(status_line_verb "$last")
  case "$verb" in done|failed) return 1 ;; esac
  moved=$(fm_meta_get "$STATE/$id.account-floor" moved_at)
  case "$moved" in
    ''|*[!0-9]*) ;;
    *) [ $(( $(date +%s) - moved )) -ge "$COOLDOWN" ] || return 1 ;;
  esac
  printf '%s\n' "$account"
}

# Succeeds when the worker is between steps: idle, with no waiting message.
between_steps() {  # <id>
  local verdict
  if find "$STATE/$1.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | grep -q .; then
    return 1
  fi
  verdict=$(fm_busy_classify_meta "$STATE/$1.meta" "$1" "$STATE" 2>/dev/null || true)
  case "$verdict" in idle\ *) return 0 ;; *) return 1 ;; esac
}

pct_of() {  # <table> <entry>
  printf '%s\n' "$1" | awk -F '\t' -v e="$2" '$1 == e { print $3; exit }'
}

move_one() {  # <id> <from> <from-pct> <to> <to-pct>
  local id=$1 from=$2 from_pct=$3 to=$4 to_pct=$5 note out rc=0
  mark_write "$STATE/$id.account-floor" "moved_at=$(date +%s)" || return 1
  printf 'from=%s\nto=%s\n' "$from" "$to" >> "$STATE/$id.account-floor" || return 1
  note="$FLOOR_TMP/$id.note"
  cat > "$note" <<EOF
You were relaunched on another Claude login because the one you ran on reached the usage floor: $from had $from_pct% left (floor ${FM_CLAUDE_ACCOUNT_FLOOR}%), and you now run on $to with $to_pct% left.
Your previous conversation did not carry over. Your worktree, branch, commits, uncommitted changes, status log, and steering inbox are all intact.
Continue the task from those records: re-read this brief, inspect the worktree and git log, read any waiting inbox messages, and pick up where the work stands. Do not report the move itself.
EOF
  out=$(fm_run_timed "$ACTION_SECS" "$CONTROL_BIN" "$id" relaunch --account "$to" --note-file "$note" 2>&1 </dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    report_write "moved $id from $from ($from_pct% left) to $to ($to_pct% left)"
  else
    report_write "could not move $id from $from to $to: $(printf '%s\n' "$out" | grep -m1 -i 'error' || printf '%s\n' "$out" | tail -n 1)"
  fi
}

cmd_sweep() {
  local listed meta id account readings table due=() due_from=() target='' target_pct candidate root
  local i pct waiting summary order failed=''
  fm_lock_try_acquire "$LOCK" || return 0
  LOCK_HELD=1
  FLOOR_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-worker-account-floor.XXXXXX") || return 1
  if ! listed=$(fm_worker_account_list claude "$CONFIG" "$LIST" 2>&1); then
    report_error_once "$(printf '%s\n' "$listed" | head -n 1)"
    return 0
  fi
  [ -n "$listed" ] || return 0
  local ids=() accounts=()
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    id=$(basename "$meta" .meta)
    fm_pr_task_id_valid "$id" || continue
    account=$(candidate_account "$id" "$listed") || continue
    ids+=("$id")
    accounts+=("$account")
  done
  if [ "${#ids[@]}" -eq 0 ]; then
    rm -f -- "$NONE_MARK" "$ERROR_MARK"
    return 0
  fi
  readings=$("$SCRIPT_DIR/fm-claude-account-quota.sh" --workers --all-scopes 2>&1) || {
    report_error_once "could not read Claude usage for the worker floor: $(printf '%s\n' "$readings" | head -n 1)"
    return 0
  }
  rm -f -- "$ERROR_MARK"
  table=$(fm_worker_account_quota_table_complete "$(fm_worker_account_quota_table "$readings")" "$listed")
  for i in "${!ids[@]}"; do
    pct=$(pct_of "$table" "${accounts[$i]}")
    case "$pct" in ''|-) continue ;; esac
    awk -v p="$pct" -v f="$FM_CLAUDE_ACCOUNT_FLOOR" 'BEGIN { exit !(p <= f) }' || continue
    due+=("${ids[$i]}")
    due_from+=("${accounts[$i]}")
  done
  if [ "${#due[@]}" -eq 0 ]; then
    rm -f -- "$NONE_MARK"
    return 0
  fi
  order=$(fm_worker_account_cleared_order "$table")
  while IFS= read -r candidate; do
    [ -n "$candidate" ] || continue
    pct=$(pct_of "$table" "$candidate")
    awk -v p="$pct" -v f="$FM_CLAUDE_ACCOUNT_FLOOR" 'BEGIN { exit !(p > f) }' || continue
    root=$candidate
    [ "$candidate" != ordinary ] || root=
    if [ -n "$root" ] && { [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; }; then
      failed="$failed $candidate=missing"
      continue
    fi
    if fm_worker_account_check claude "$candidate" "$root" claude '' "config/$LIST" "$CONFIG" 2>/dev/null; then
      target=$candidate
      target_pct=$pct
      break
    fi
    failed="$failed $candidate=$FM_WORKER_ACCOUNT_CHECK_WHY"
  done <<< "$order"
  if [ -z "$target" ]; then
    waiting=$(printf '%s\n' "${due[@]}" | sort | paste -sd ' ' -)
    if [ "$(mark_read "$NONE_MARK")" != "$waiting" ]; then
      summary=$(fm_worker_account_readings_summary "$table" "$failed")
      report_write "no Claude login clears the ${FM_CLAUDE_ACCOUNT_FLOOR}% floor for $waiting, so none was moved: $summary" \
        && mark_write "$NONE_MARK" "$waiting"
    fi
    return 0
  fi
  rm -f -- "$NONE_MARK"
  for i in "${!due[@]}"; do
    between_steps "${due[$i]}" || continue
    move_one "${due[$i]}" "${due_from[$i]}" "$(pct_of "$table" "${due_from[$i]}")" "$target" "$target_pct" || true
  done
}

case "${1:-}" in
  -h|--help) usage ;;
  tick) cmd_tick ;;
  sweep) cmd_sweep ;;
  *) usage >&2; exit 2 ;;
esac
