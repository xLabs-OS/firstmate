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
# Every declared entry is read in ONE quota-axi call that reports a separate
# Claude lane per login:
#   env -u CLAUDE_CONFIG_DIR QUOTA_AXI_CLAUDE_PROFILES=<path entries, joined by :> \
#     quota-axi --provider claude --json --full
# with the environment credentials Claude ranks above a stored login removed,
# so no ambient token answers for a lane. Each path entry binds to the lane
# whose accountLocator names that config directory, and `ordinary` to the
# default login's lane (~/.claude, read with CLAUDE_CONFIG_DIR unset, which is
# the Keychain item a CLAUDE_CONFIG_DIR=~/.claude read cannot reach); quota-axi
# reports that lane only while the default login holds a credential. A path
# entry holding the path delimiter, an entry two lanes could answer, or one no
# lane answers is reported unmeasured. QUOTA_AXI_SNAPSHOT and
# QUOTA_AXI_CLAUDE_SWAP are removed from the read so neither a fixture nor
# another account source can answer for these logins. quota-axi exits nonzero
# when it cannot measure a lane, for example when the vendor rate-limits the
# quota endpoint, yet still prints a valid snapshot naming that state; such a
# snapshot is kept, so the account is reported unmeasured with the vendor's own
# reason rather than as an unreadable root.
#
# Each entry binds to its own lane and to the scopes that bound
# --model: all_models/all_products plus model:<id> and product:<id> for the
# bare id. This prints facts only; it never judges eligibility or picks an
# account. The quota-array-dispatch skill applies its gates and spendPriority
# ranking to these rows and chooses the --account to pass.
#
# Output (stdout, TOON-style block), one or more lines per declared entry in
# file order:
#   claude-account-quota:
#     row: <entry>  root=<dir>  scope=<scope>  status=..  remaining=..%  spendPriority=..  runway=..  usableRunwaySeconds=..  confidence=..
#     row: <entry>  root=<dir>  uncertainty: <why this account is not fully measured>
#   usableRunwaySeconds is that scope's own runway time from the same snapshot,
#   printed whenever quota-axi reports it and always for projected_exhaustion,
#   where `-` means the snapshot gave no finite time. confidence is the
#   runway's projectionConfidence, the default TOON's confidence column.
#   Uncertainty names a failed or invalid read, quota-axi's own unknown or
#   rate-limited state and reason, a missing claude row, or no applicable scope.
#   A missing quota-axi prints `error: quota-axi not installed` in the block.
#   Readings exit 0. Exit 2 for a usage error, an absent list, or a list that
#   bin/fm-worker-account-lib.sh refuses, which is actionable, never selected
#   around.
#
# Data only: this never launches Claude, checks a sign-in, or changes any home
# or account file. quota-axi may delegate an expired session's renewal to the
# Claude CLI that owns that login, exactly as launching Claude on it would; a
# login it still cannot read stays unmeasured. bin/fm-spawn.sh runs the
# sign-in check for the account a launch names.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"

FM_CLAUDE_ACCOUNT_QUOTA_SECONDS=${FM_CLAUDE_ACCOUNT_QUOTA_SECONDS:-60}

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
LIST_FILE=claude-accounts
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

command -v jq >/dev/null 2>&1 || die "jq is required"
if [ -n "$ACCOUNT" ]; then
  case "$ACCOUNT" in
    *[[:cntrl:]]*) die "--account must be ordinary or one absolute config directory" ;;
    ordinary|/*) LISTED=$ACCOUNT ;;
    *) die "--account must be ordinary or one absolute config directory" ;;
  esac
else
  LISTED=$(fm_worker_account_list claude "$CONFIG" "$LIST_FILE") || exit 2
  [ -n "$LISTED" ] || die "this home declares no config/$LIST_FILE; there is nothing to measure"
fi

if ! command -v quota-axi >/dev/null 2>&1; then
  printf 'claude-account-quota:\n  error: quota-axi not installed\n'
  exit 0
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-claude-account-quota.XXXXXX") || die "cannot create a scratch directory"
trap 'rm -rf "$WORK"' EXIT

# The path entries become the opted-in profile lanes; `ordinary` is the default
# lane, which needs no opt-in.
DEFAULT_ROOT="${HOME:?HOME is required to measure the ordinary account}/.claude"
PROFILES=
while IFS= read -r entry; do
  case "$entry" in ordinary|*:*) continue ;; esac
  PROFILES=${PROFILES:+$PROFILES:}$entry
done <<< "$LISTED"
SHED=()
for var in $FM_WORKER_ACCOUNT_CLAUDE_SHED; do SHED+=(-u "$var"); done
READ_ERROR=
if fm_run_timed "$FM_CLAUDE_ACCOUNT_QUOTA_SECONDS" env -u QUOTA_AXI_SNAPSHOT -u QUOTA_AXI_CLAUDE_SWAP \
    -u CLAUDE_CONFIG_DIR "${SHED[@]}" QUOTA_AXI_CLAUDE_PROFILES="$PROFILES" \
    quota-axi --provider claude --json --full > "$WORK/snapshot.json" 2>/dev/null </dev/null; then
  fm_quota_json_valid < "$WORK/snapshot.json" || READ_ERROR="quota-axi returned an invalid snapshot"
elif ! fm_quota_json_valid < "$WORK/snapshot.json"; then
  READ_ERROR="quota-axi could not read the declared accounts"
fi

# Every entry becomes {account, root, lane} or {account, root, error}.
: > "$WORK/accounts.jsonl"
while IFS= read -r entry; do
  root=$entry
  [ "$entry" != ordinary ] || root=$DEFAULT_ROOT
  if [ -n "$READ_ERROR" ]; then
    jq -cn --arg account "$entry" --arg root "$root" --arg error "$READ_ERROR" '{account: $account, root: $root, error: $error}'
  else
    case "$entry" in
      ordinary) profile=false ;;
      *:*) profile=delimiter ;;
      *) profile=true ;;
    esac
    jq -c --arg account "$entry" --arg root "$root" --arg profile "$profile" --arg profiles "$PROFILES" '
      ($profiles | split(":")) as $listed |
      [.providers[]? | select(.provider == "claude" and .accountLocator.kind == "config-dir"
        and .accountLocator.path == $root)] as $lanes |
      # The default lane is the one quota-axi adds for the ordinary login, so
      # a path that is also an opted-in profile cannot tell the two apart.
      (if $profile == "delimiter" then {error: "this path holds the path delimiter, so quota-axi cannot list it as a profile"}
       elif $profile == "false" and ($listed | index($root)) != null then {error: "the ordinary login and a declared path share this config directory"}
       elif ($lanes | length) == 0 then {error: "quota-axi reported no lane for this login (no stored credential it could find)"}
       elif ($lanes | length) > 1 then {error: "quota-axi reported more than one lane for this login"}
       else {lane: $lanes[0]} end) as $bound |
      {account: $account, root: $root} + $bound
    ' "$WORK/snapshot.json"
  fi >> "$WORK/accounts.jsonl" || die "cannot record the quota reading for $entry"
done <<< "$LISTED"

jq -rs --arg model "$MODEL" --argjson all "$ALL_SCOPES" '
  def flat: tostring | gsub("[\t\r\n]"; " ");
  def show($value): ($value // "-") | flat;
  def bare($m): ($m | split("/") | last);
  def applicable($row):
    bare($model) as $b |
    [$row.quotaSemantics.effectiveAvailability[]? | select(
      $all or .scope == "all_models" or .scope == "all_products" or
      ($model != "" and (.scope == ("model:" + $b) or .scope == ("product:" + $b)))
    )];
  "claude-account-quota:",
  (.[] | "  row: \(.account | flat)  root=\(.root | flat)" as $head |
    if .error then "\($head)  uncertainty: \(.error | flat)"
    else
      .lane as $row |
      if $row == null then "\($head)  uncertainty: no claude quota row"
      else
        applicable($row) as $rows |
        (if (["known", "partial"] | index($row.quotaSemantics.status)) == null then
          "\($head)  uncertainty: quota \(show($row.quotaSemantics.status))\(if $row.state.status then " (\($row.state.status | flat): \(show($row.state.error)))" else "" end)"
         else empty end),
        (if ($rows | length) == 0 then "\($head)  uncertainty: no applicable quota scope" else empty end),
        ($rows[] | "\($head)  scope=\(.scope | flat)  status=\(show(.status))  remaining=\(show(.effectivePercentRemaining))%  spendPriority=\(show(.selection.spendPriority))  runway=\(show(.runway.status))"
          + (if .runway.usableRunwaySeconds != null or .runway.status == "projected_exhaustion"
             then "  usableRunwaySeconds=\(show(.runway.usableRunwaySeconds))" else "" end)
          + ((.runway.projectionConfidence // .confidence) as $c | if $c then "  confidence=\($c | flat)" else "" end))
      end
    end)
' "$WORK/accounts.jsonl" || die "cannot format the quota readings"
