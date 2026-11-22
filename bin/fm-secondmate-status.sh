#!/usr/bin/env bash
# fm-secondmate-status.sh - the one owner of a second mate's status in
# data/secondmates.md: active, paused, or ended, each since a date.
#
# Usage:
#   fm-secondmate-status.sh get <id>
#   fm-secondmate-status.sh list [--attention]
#   fm-secondmate-status.sh set <id> <active|paused|ended> [--since YYYY-MM-DD]
#
# get prints the status routing honors for one mate as key=value lines:
# effective, registry, since, charter, mismatch, and reason.
# bin/fm-secondmate-registry-lib.sh secondmate_status_effective owns that
# reconciliation: a registry entry without a status reads as active, and when
# the mates list and the rendered copy in the mate's charter job half disagree,
# the mate reads as paused (never active) and the reason names both values.
# list prints one line per registered mate, "<id> <effective> [since <date>]"
# plus any mismatch reason; --attention prints only mates that are not plainly
# active, which is what the session-start digest shows.
#
# set is the only writer of the status field. Under the registry lock it
# rewrites that one entry's suffix to "...; added <date>; status: <status>
# since <date>)" in a single atomic rename (--since defaults to today), then
# renders the same value into field 8 of the mate's charter job half when it
# has one: the home's data/charter.md for a local route, or this home's
# data/<id>/brief.md, the source a remote charter is provisioned from. The
# registry is written first, so a crash or failure between the two writes
# leaves a disagreement that every reader treats as paused, never as active;
# the command then exits 1 naming what to rerun. A legacy charter or a job half
# without a numbered status field gets nothing rendered. set never steers a
# running mate: it prints the steer that tells one about the change.
#
# Readers that enforce status: bin/fm-backlog-handoff.sh refuses new queued
# work for a paused or ended mate; bin/fm-session-start.sh lists mates needing
# attention; bin/fm-fleet-snapshot.sh carries the registry value. Offboarding,
# steering, relaunch, and retirement stay available whatever the status.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
REG="$DATA/secondmates.md"

# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-secondmate-charter-lib.sh
. "$SCRIPT_DIR/fm-secondmate-charter-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '5,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

registry_present() {
  [ -f "$REG" ] && [ ! -L "$REG" ] || die "secondmate registry is unavailable or unsafe: $REG"
}

print_get() {
  local id=$1
  secondmate_status_effective "$REG" "$id" || die "secondmate $id has no single valid entry in $REG"
  printf 'id=%s\n' "$id"
  printf 'effective=%s\n' "$SECONDMATE_STATUS_EFFECTIVE"
  printf 'registry=%s\n' "$SECONDMATE_STATUS_REGISTRY"
  printf 'since=%s\n' "${SECONDMATE_STATUS_SINCE:--}"
  printf 'charter=%s\n' "$SECONDMATE_STATUS_CHARTER"
  printf 'mismatch=%s\n' "$SECONDMATE_STATUS_MISMATCH"
  printf 'reason=%s\n' "${SECONDMATE_STATUS_REASON:--}"
}

cmd_list() {
  local attention=0 line id rc=0 lines=()
  case "${1:-}" in
    --attention) attention=1 ;;
    '') ;;
    *) usage ;;
  esac
  [ "$#" -le 1 ] || usage
  [ -e "$REG" ] || [ -L "$REG" ] || return 0
  registry_present
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "- "*) lines+=("$line") ;; esac
  done < "$REG"
  for line in ${lines[@]+"${lines[@]}"}; do
    if ! secondmate_registry_parse_line "$line"; then
      printf 'malformed entry, routing must not use it: %s\n' "$line"
      rc=1
      continue
    fi
    id=$SECONDMATE_REGISTRY_ID
    if ! secondmate_status_effective "$REG" "$id"; then
      printf '%s unreadable: the id has no single valid entry\n' "$id"
      rc=1
      continue
    fi
    if [ "$attention" -eq 1 ] && [ "$SECONDMATE_STATUS_EFFECTIVE" = active ] && [ "$SECONDMATE_STATUS_MISMATCH" -eq 0 ]; then
      continue
    fi
    printf '%s %s' "$id" "$SECONDMATE_STATUS_EFFECTIVE"
    [ -z "$SECONDMATE_STATUS_SINCE" ] || printf ' since %s' "$SECONDMATE_STATUS_SINCE"
    [ "$SECONDMATE_STATUS_MISMATCH" -eq 0 ] || printf ' (treated as %s: %s)' "$SECONDMATE_STATUS_EFFECTIVE" "$SECONDMATE_STATUS_REASON"
    printf '\n'
  done
  return "$rc"
}

LOCK=
LOCK_HELD=0
TMP_REG=
cleanup() {
  [ -z "$TMP_REG" ] || rm -f -- "$TMP_REG"
  if [ "$LOCK_HELD" -eq 1 ]; then
    fm_lock_release "$LOCK"
    LOCK_HELD=0
  fi
}

cmd_set() {
  local id=${1:-} status=${2:-} since line prefix new_line out charter render_rc=0 entry_re
  [ -n "$id" ] && [ -n "$status" ] || usage
  shift 2
  since=$(date +%F)
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --since) [ "$#" -ge 2 ] || usage; since=$2; shift 2 ;;
      --since=*) since=${1#--since=}; shift ;;
      *) usage ;;
    esac
  done
  case "$id" in ''|*[!A-Za-z0-9._-]*) die "invalid secondmate id: $id" ;; esac
  case "$status" in active|paused|ended) ;; *) die "status must be active, paused, or ended (got '$status')" ;; esac
  [[ "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "--since must be a YYYY-MM-DD date (got '$since')"
  registry_present

  trap cleanup EXIT
  mkdir -p "$STATE"
  LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$LOCK" || die "cannot lock the secondmate registry"
  LOCK_HELD=1

  secondmate_registry_validate_bindings "$REG" secondmate_registry_path_key "$id" \
    || die "$SECONDMATE_REGISTRY_ERROR"
  secondmate_registry_line_for_id "$REG" "$id" || die "secondmate $id has no single valid entry in $REG"
  line=$SECONDMATE_REGISTRY_LINE
  entry_re='^(.*;[[:space:]]*added[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2})(;[[:space:]]*status:[^)]*)?\)[[:space:]]*$'
  [[ "$line" =~ $entry_re ]] || die "cannot locate the dated suffix of secondmate $id's entry"
  prefix=${BASH_REMATCH[1]}
  new_line="$prefix; status: $status since $since)"
  secondmate_registry_parse_line "$new_line" && [ "$SECONDMATE_REGISTRY_ID" = "$id" ] \
    && [ "$SECONDMATE_REGISTRY_STATUS" = "$status" ] \
    || die "the rewritten entry for $id would not parse; the mates list is unchanged"

  TMP_REG=$(mktemp "$DATA/.secondmates.md.XXXXXX") || die "cannot stage the mates list"
  cp -p -- "$REG" "$TMP_REG" || die "cannot stage the mates list"
  while IFS= read -r out || [ -n "$out" ]; do
    if [ "$out" = "$line" ]; then
      printf '%s\n' "$new_line"
    else
      printf '%s\n' "$out"
    fi
  done < "$REG" > "$TMP_REG" || die "cannot stage the mates list"
  mv -f -- "$TMP_REG" "$REG" || die "cannot publish the mates list; it is unchanged"
  TMP_REG=

  if [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ]; then
    charter="$DATA/$id/brief.md"
  else
    charter="$SECONDMATE_REGISTRY_HOME/data/charter.md"
  fi
  if fm_charter_is_job_half "$charter"; then
    fm_charter_status_write "$charter" "$status" "$since" || render_rc=$?
    case "$render_rc" in
      0) printf 'rendered: %s field 8 now reads %s\n' "$charter" "$(fm_charter_status_line "$status" "$since")" ;;
      2) printf 'not rendered: %s has no "## 8. Status" field\n' "$charter" ;;
      *)
        printf 'error: the mates list now says %s since %s for %s, but rendering it into %s failed; routing treats %s as paused until "%s set %s %s --since %s" succeeds\n' \
          "$status" "$since" "$id" "$charter" "$id" "$0" "$id" "$status" "$since" >&2
        exit 1
        ;;
    esac
  else
    printf 'not rendered: %s is not a charter job half\n' "$charter"
  fi
  [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] \
    || printf 'note: the remote host copy of %s charter changes only when its route is provisioned again with bin/fm-remote-home-seed.sh\n' "$id"
  print_get "$id"
  printf 'next: a running %s learns this from a steer, for example: bin/fm-send.sh %s "Your status in the mates list is now %s since %s."\n' \
    "$id" "$id" "$status" "$since"
}

case "${1:-}" in
  get) [ "$#" -eq 2 ] || usage; registry_present; print_get "$2" ;;
  list) shift; cmd_list "$@" ;;
  set) shift; cmd_set "$@" ;;
  -h|--help) sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) usage ;;
esac
