#!/usr/bin/env bash
# fm-resume-session-start.sh - give a resumed Claude primary one turn when the
# process that held its home is gone.
#
# Usage (internal):
#   fm-resume-session-start.sh          hook mode, from bin/fm-sessionstart-run.sh
#                                       on a Claude `resume` source
#   fm-resume-session-start.sh wait <session-pid> <session-identity>
#                                       the detached waiter hook mode starts
#
# WHY. A resumed Claude session takes no turn until something types into it,
# and on Claude only a turn's Stop or StopFailure hook re-arms the watcher
# (bin/fm-claude-stop-autoarm.sh). When a terminal server or the Mac restarts,
# every pane comes back as `claude --resume`: the SessionStart nudge
# (bin/fm-sessionstart-nudge.sh) prints its instruction into context, but no
# turn runs, so the home stays unsupervised until a person or a steer types
# into it. This owner types that one session-start prompt itself.
#
# HOOK MODE acts only when all of these hold, and otherwise does nothing:
#   - this is a genuine primary (the run wrapper already applied the gate-agent
#     and primary-scope checks) and this process runs inside a Claude harness;
#   - state/.lock exists, its holder is not this session, and the holder is
#     gone (bin/fm-session-lock-lib.sh's reclaim verdict says it may be
#     reclaimed), so a home whose lock a live process holds is never touched;
#   - the pane runtime injected this session's own pane (bin/fm-own-pane-lib.sh);
#   - state/.resume-session-start does not already name this session process.
# It then records the new session pid and identity in that marker and starts
# the waiter detached, in its own process group, so it outlives the hook. It
# never prints: the hook's stdout is model context, and the nudge wrapper
# still prints its instruction exactly as before.
#
# WAIT MODE polls every FM_RESUME_SESSION_START_POLL seconds (2) for up to
# FM_RESUME_SESSION_START_WAIT seconds (1800, an honest guess at the longest a
# resumed pane needs to render after a restart storm). It stops without typing
# when the marker no longer names its session, the session process is gone or
# its pid answers to another identity, or a live process now holds the lock
# (the session took its own turn, or another session took the home). Once the
# pane is proven to be this session's own Claude pane, idle, with a positively
# empty composer, it writes the fixed session-start operational input and
# submits it once through the shared pane-submit path. Whatever that submit's
# verdict, the marker records it and the waiter never types again, so each
# resumed process gets at most one prompt. That turn runs the session start,
# which reclaims the dead lock, and its ordinary Stop arms the watcher, whose
# downtime recovery resurfaces anything queued while the home was down.
#
# ACCOUNT GATE (leads under the parent's account rotation). In a local
# secondmate home whose parent declares config/secondmate-claude-accounts, the
# waiter
# first measures the login this session runs under (its CLAUDE_CONFIG_DIR, or
# `ordinary` when unset) with bin/fm-claude-account-quota.sh --account. When
# that login does not clear the rotation floor (bin/fm-worker-account-lib.sh:
# under FM_CLAUDE_ACCOUNT_FLOOR percent left on any scope, or unreadable), it
# types nothing and instead appends one `blocked` line to the parent channel
# asking for a fresh relaunch, which re-runs the rotation and picks another
# account; prompting the resumed session would spend its turn on an account
# the captain's rule forbids. A main home, a remote mate, or a parent without
# the list skips the gate.
#
# STATE: state/.resume-session-start holds "<pid>\t<identity>\t<outcome>",
# where outcome is waiting, submitted:<verdict>, or ended:<why>; and
# state/.resume-session-start.log keeps a bounded line per outcome.
# Bash 3.2 compatible.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
MARKER="$STATE/.resume-session-start"
LOG="$STATE/.resume-session-start.log"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"
# shellcheck source=bin/fm-own-pane-lib.sh
. "$SCRIPT_DIR/fm-own-pane-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"

SESSION_START_TEXT="Run \`bin/fm-session-start.sh\` now, exactly once, before executing any other instructions."

numeric_or() {  # <value> <default>
  case "$1" in ''|0*|*[!0-9]*) printf '%s\n' "$2" ;; *) printf '%s\n' "$1" ;; esac
}

log_line() {  # <text>
  local tmp
  printf '%s\t%s\n' "$(date +%s)" "$1" >> "$LOG" 2>/dev/null || return 0
  if [ "$(wc -l < "$LOG" 2>/dev/null | tr -d ' ')" -gt 200 ] 2>/dev/null; then
    tmp=$(mktemp "$LOG.XXXXXX" 2>/dev/null) || return 0
    tail -n 100 "$LOG" > "$tmp" 2>/dev/null && mv -f "$tmp" "$LOG" 2>/dev/null
    rm -f "$tmp" 2>/dev/null || true
  fi
}

marker_write() {  # <pid> <identity> <outcome>
  local tmp
  tmp=$(mktemp "$MARKER.XXXXXX" 2>/dev/null) || return 1
  if printf '%s\t%s\t%s\n' "$1" "$2" "$3" > "$tmp" && mv -f "$tmp" "$MARKER"; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  return 1
}

# True when the marker names exactly <pid> under <identity>.
marker_names() {  # <pid> <identity>
  local pid identity _
  [ -f "$MARKER" ] && [ ! -L "$MARKER" ] || return 1
  IFS="$(printf '\t')" read -r pid identity _ < "$MARKER" 2>/dev/null || return 1
  [ "$pid" = "$1" ] && [ "$identity" = "$2" ]
}

# True when a live process holds the home lock, or the lock cannot be judged.
lock_held_live() {
  local lock_pid
  [ -f "$STATE/.lock" ] || return 1
  [ ! -L "$STATE/.lock" ] || return 0
  lock_pid=$(head -n 1 "$STATE/.lock" 2>/dev/null) || return 0
  fm_session_lock_pid_blocks_reclaim "$lock_pid"
}

hook_mode() {
  local session identity pids
  [ -f "$STATE/.lock" ] && [ ! -L "$STATE/.lock" ] || return 0
  pids=$(fm_harness_ancestry_pids) || return 0
  session=$(fm_session_lock_anchor_pid) || return 0
  fm_proc_info "$session" || return 0
  fm_harness_process_matches "$FM_PROC_COMM" "$FM_PROC_ARGS" || return 0
  [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || return 0
  # This session already holds the lock: a resume inside the same process.
  fm_harness_pid_listed "$(head -n 1 "$STATE/.lock" 2>/dev/null)" "$pids" && return 0
  lock_held_live && return 0
  fm_own_pane_resolve || return 0
  identity=$(fm_pid_identity "$session") || return 0
  [ -n "$identity" ] || return 0
  marker_names "$session" "$identity" && return 0
  marker_write "$session" "$identity" waiting || return 0
  log_line "armed	session=$session	pane=$FM_OWN_PANE_TRANSPORT:$FM_OWN_PANE_TARGET"
  set -m
  nohup "$SCRIPT_DIR/fm-resume-session-start.sh" wait "$session" "$identity" >/dev/null 2>&1 </dev/null &
  set +m
  disown "$!" 2>/dev/null || true
  return 0
}

# The account gate (header). Returns 0 to go on prompting, 1 after reporting
# to the parent instead.
account_gate() {  # <session-pid> <identity>
  local entry readings row state pct why reading rc=0
  fm_parent_channel_destination "$FM_HOME" "$STATE" >/dev/null 2>&1 || return 0
  [ "$FM_PARENT_CHANNEL_ROUTE" = local ] && [ -f "$FM_SECONDMATE_PARENT_HOME/config/secondmate-claude-accounts" ] || return 0
  entry=${CLAUDE_CONFIG_DIR:-ordinary}
  readings=$("$SCRIPT_DIR/fm-claude-account-quota.sh" --all-scopes --account "$entry" 2>&1) || true
  row=$(fm_worker_account_quota_table "$readings" | head -n 1)
  IFS="$(printf '\t')" read -r _ state pct why <<< "$row"
  [ "$state" != cleared ] || return 0
  case "$state" in
    low) reading="$pct% left, under the ${FM_CLAUDE_ACCOUNT_FLOOR}% floor" ;;
    *) reading="unreadable: ${why:-no reading}" ;;
  esac
  fm_parent_channel_report "$FM_HOME" "$STATE" \
    "blocked [key=resume-account-$1]: lead $FM_PARENT_CHANNEL_ID resumed on Claude account $entry ($(fm_parent_channel_clean_note "$reading")) and was not prompted; relaunch it with bin/fm-control.sh $FM_PARENT_CHANNEL_ID relaunch so the account rotation picks another account" \
    "resume-account-$1" || rc=$?
  marker_write "$1" "$2" "ended:account-$state" || true
  log_line "ended	session=$1	account $entry $reading; parent report rc=$rc"
  return 1
}

wait_mode() {  # <session-pid> <identity>
  local session=$1 identity=$2 deadline poll message verdict now
  poll=$(numeric_or "${FM_RESUME_SESSION_START_POLL:-}" 2)
  deadline=$((SECONDS + $(numeric_or "${FM_RESUME_SESSION_START_WAIT:-}" 1800)))
  fm_backend_source tmux || exit 0
  fm_own_pane_resolve || { log_line "ended	session=$session	no pane"; exit 0; }
  account_gate "$session" "$identity" || exit 0
  while :; do
    marker_names "$session" "$identity" || { log_line "ended	session=$session	superseded"; exit 0; }
    now=$(fm_pid_identity "$session" 2>/dev/null) || now=
    if ! fm_pid_alive "$session" || [ "$now" != "$identity" ]; then
      marker_write "$session" "$identity" "ended:session-gone" || true
      log_line "ended	session=$session	session gone"
      exit 0
    fi
    if lock_held_live; then
      marker_write "$session" "$identity" "ended:lock-held" || true
      log_line "ended	session=$session	a live process holds the lock"
      exit 0
    fi
    if fm_own_pane_claude_ready "$session"; then
      # Claim the one submission before typing, so nothing can type twice.
      marker_write "$session" "$identity" submitting || exit 0
      verdict=unwritten
      if fm_operational_record_write "$STATE" session-start "$SESSION_START_TEXT" message; then
        verdict=$(fm_own_pane_submit "$message")
      fi
      marker_write "$session" "$identity" "submitted:${verdict:-unknown}" || true
      log_line "submitted	session=$session	verdict=${verdict:-unknown}"
      exit 0
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      marker_write "$session" "$identity" "ended:never-idle" || true
      log_line "ended	session=$session	the pane never read idle with an empty composer"
      exit 0
    fi
    sleep "$poll"
  done
}

case "${1:-}" in
  '') hook_mode; exit 0 ;;
  wait)
    case "${2:-}" in ''|*[!0-9]*) exit 2 ;; esac
    [ -n "${3:-}" ] || exit 2
    wait_mode "$2" "$3"
    ;;
  -h|--help) sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) exit 2 ;;
esac
