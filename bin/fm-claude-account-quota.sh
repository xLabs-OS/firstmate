#!/usr/bin/env bash
# fm-claude-account-quota.sh - measure each Claude account a home declares in
# config/claude-accounts, in isolation, and print each one's quota facts.
#
# Usage:
#   fm-claude-account-quota.sh [--model <model> | --all-scopes] [--leads | --workers | --account <entry>]
#
# --leads measures config/secondmate-claude-accounts, the leads' own rotation
# list (bin/fm-worker-account-lib.sh), instead of config/claude-accounts.
# --workers measures config/worker-claude-accounts, the logins a ship or scout
# may be moved to at the floor (bin/fm-worker-account-floor.sh).
#
# --all-scopes prints every quota scope each lane reports instead of only the
# scopes that bound one model, for a caller that must hold every scope to a
# floor because it cannot know which model a launch will spend (a lead launched
# on its default model).
#
# --account measures that one entry (`ordinary` or an absolute config
# directory, as a list line would hold it) instead of the home's list, for a
# caller that knows which login a session runs under but whose home declares
# no list (bin/fm-resume-session-start.sh).
#
# Every entry is read in ONE quota-axi call that reports a separate Claude lane
# per login (QUOTA_AXI_CLAUDE_PROFILES), `ordinary` meaning the default login's
# lane. Prints a `claude-account-quota:` block of facts and never picks an
# account. bin/fm-account-quota-lib.sh owns the read, the output rows, and the
# exit codes; bin/fm-codex-account-quota.sh is the Codex counterpart.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-account-quota-lib.sh
. "$SCRIPT_DIR/fm-account-quota-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 2; }
usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "${BASH_SOURCE[0]}"
}

MODEL=
ACCOUNT=
ALL_SCOPES=false
LIST_FILE=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --all-scopes) ALL_SCOPES=true; shift ;;
    --leads) LIST_FILE=secondmate-claude-accounts; shift ;;
    --workers) LIST_FILE=worker-claude-accounts; shift ;;
    --account)
      [ -n "${2-}" ] || die "--account needs a value"
      ACCOUNT=$2
      shift 2
      ;;
    --model)
      [ -n "${2-}" ] || die "--model needs a value"
      MODEL=$2
      shift 2
      ;;
    --model=*)
      MODEL=${1#--model=}
      [ -n "$MODEL" ] || die "--model needs a value"
      shift
      ;;
    -h|--help|help) usage; exit 0 ;;
    *) die "unexpected argument: $1" ;;
  esac
done
[ "$MODEL" != default ] || MODEL=

if [ -n "$ACCOUNT" ]; then
  case "$ACCOUNT" in
    *[[:cntrl:]]*) die "--account must be ordinary or one absolute config directory" ;;
    ordinary|/*) ;;
    *) die "--account must be ordinary or one absolute config directory" ;;
  esac
fi

fm_account_quota_report claude "$CONFIG" "$MODEL" "$LIST_FILE" "$ALL_SCOPES" "$ACCOUNT"
