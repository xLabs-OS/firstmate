#!/usr/bin/env bash
# fm-account-quota-lib.sh - the single owner of measuring each account a home
# declares in a runner's account list (config/claude-accounts or
# config/codex-accounts), in isolation, and printing each one's quota facts.
# Sourced by bin/fm-claude-account-quota.sh and bin/fm-codex-account-quota.sh,
# which own only their argument parsing.
#
# fm_account_quota_report <harness> <config-dir> <model> [<list-file>] [<all-scopes>] [<account>]
# <list-file> replaces the runner's declared list for Claude only
# (secondmate-claude-accounts for the lead rotation, worker-claude-accounts for
# the worker floor; bin/fm-worker-account-lib.sh). <all-scopes> `true` prints
# every quota scope each entry reports instead of only the scopes that bound
# <model>. <account>, when set, is the one entry measured instead of a list.
#
# Codex: for every declared entry, in file order, runs
#   CODEX_HOME=<root> quota-axi --provider codex --profile-only --json
# where <root> is the entry's own directory, or ~/.codex for `ordinary`.
# --profile-only reads only that root's credential file (no Keychain, refresh,
# fallback, or cache), so each row is that account's own quota and never the
# ambient account's.
#
# Claude: every declared entry is read in ONE quota-axi call that reports a
# separate Claude lane per login:
#   env -u CLAUDE_CONFIG_DIR QUOTA_AXI_CLAUDE_PROFILES=<path entries, joined by :> \
#     quota-axi --provider claude --json --full
# with the environment credentials Claude ranks above a stored login removed,
# so no ambient token answers for a lane. Each path entry binds to the lane
# whose accountLocator names that config directory, and `ordinary` to the
# default login's lane (~/.claude, read with CLAUDE_CONFIG_DIR unset, which is
# the Keychain item a CLAUDE_CONFIG_DIR=~/.claude read cannot reach); quota-axi
# reports that lane only while the default login holds a credential. A path
# entry holding the path delimiter, an entry two lanes could answer, or one no
# lane answers is reported unmeasured. QUOTA_AXI_CLAUDE_SWAP is removed from
# the read so no other account source can answer for these logins. quota-axi
# may delegate an expired session's renewal to the Claude CLI that owns that
# login, exactly as launching Claude on it would; a login it still cannot read
# stays unmeasured.
#
# QUOTA_AXI_SNAPSHOT is removed from every read so a fixture for one account
# cannot answer for all. quota-axi exits nonzero when it cannot measure a
# provider or lane, for example when the vendor rate-limits the quota
# endpoint, yet still prints a valid snapshot naming that state; such a
# snapshot is kept, so the account is reported unmeasured with the vendor's own
# reason rather than as an unreadable root.
#
# Each entry binds to its own snapshot's <harness> row (Codex) or its own lane
# (Claude) and to the scopes that bound <model>: all_models/all_products plus
# model:<id> and product:<id> for the bare id. This prints facts only; it never
# judges eligibility or picks an account. The quota-array-dispatch skill
# applies its gates and spendPriority ranking to these rows and chooses the
# --account to pass.
#
# Output (stdout, TOON-style block), one or more lines per declared entry in
# file order:
#   <harness>-account-quota:
#     row: <entry>  root=<dir>  scope=<scope>  status=..  remaining=..%  spendPriority=..  runway=..  usableRunwaySeconds=..  confidence=..
#     row: <entry>  root=<dir>  uncertainty: <why this account is not fully measured>
#   usableRunwaySeconds is that scope's own runway time from the same snapshot,
#   printed whenever quota-axi reports it and always for projected_exhaustion,
#   where `-` means the snapshot gave no finite time. confidence is the
#   runway's projectionConfidence, the default TOON's confidence column.
#   Uncertainty names a failed or invalid read, quota-axi's own unknown or
#   rate-limited state and reason, a missing <harness> row or lane, or no
#   applicable scope. A missing quota-axi prints `error: quota-axi not
#   installed` in the block. Readings return 0. Returns 2, with one error, for
#   a missing jq, an absent list, or a list that bin/fm-worker-account-lib.sh
#   refuses, which is actionable, never selected around.
#
# Data only: this never launches a runner, checks a sign-in, writes a
# credential, or changes any home or account file. bin/fm-spawn.sh runs the
# sign-in check for the account a launch names.
#
# FM_ACCOUNT_QUOTA_SECONDS bounds each read (default 60); for Claude, the older
# FM_CLAUDE_ACCOUNT_QUOTA_SECONDS is honored when FM_ACCOUNT_QUOTA_SECONDS is unset.

# shellcheck source=bin/fm-worker-account-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-quota-axi-lib.sh"

fm_account_quota_report() {
  local harness=$1 config=$2 model=$3 list_override=${4:-} all=${5:-false} account=${6:-}
  local file var listed work entry root error rc=0 seconds=60
  [ "$harness" != claude ] || seconds=${FM_CLAUDE_ACCOUNT_QUOTA_SECONDS:-60}
  seconds=${FM_ACCOUNT_QUOTA_SECONDS:-$seconds}
  file=$(fm_worker_account_list_file "$harness") || {
    printf 'error: %s has no declared account list\n' "$harness" >&2
    return 2
  }
  [ "$harness" != claude ] || file=${list_override:-$file}
  var=$(fm_worker_account_root_var "$harness")
  command -v jq >/dev/null 2>&1 || { printf 'error: jq is required\n' >&2; return 2; }
  if [ -n "$account" ]; then
    listed=$account
  else
    listed=$(fm_worker_account_list "$harness" "$config" "$list_override") || return 2
    [ -n "$listed" ] || {
      printf 'error: this home declares no config/%s; there is nothing to measure\n' "$file" >&2
      return 2
    }
  fi

  if ! command -v quota-axi >/dev/null 2>&1; then
    printf '%s-account-quota:\n  error: quota-axi not installed\n' "$harness"
    return 0
  fi

  work=$(mktemp -d "${TMPDIR:-/tmp}/fm-$harness-account-quota.XXXXXX") || {
    printf 'error: cannot create a scratch directory\n' >&2
    return 2
  }

  # Every entry becomes {account, root, snapshot}, {account, root, lane}, or
  # {account, root, error}.
  : > "$work/accounts.jsonl"
  if [ "$harness" = claude ]; then
    _fm_account_quota_claude_lanes "$work" "$seconds" "$listed" || {
      rm -rf "$work"
      return 2
    }
  else
    while IFS= read -r entry; do
      root=$entry
      [ "$entry" != ordinary ] || root="${HOME:?HOME is required to measure the ordinary account}/.$harness"
      error=
      if fm_run_timed "$seconds" env -u QUOTA_AXI_SNAPSHOT "$var=$root" \
          quota-axi --provider "$harness" --profile-only --json > "$work/snapshot.json" 2>/dev/null </dev/null; then
        fm_quota_json_valid < "$work/snapshot.json" || error="quota-axi returned an invalid snapshot"
      elif ! fm_quota_json_valid < "$work/snapshot.json"; then
        error="quota-axi could not read this account"
      fi
      if [ -n "$error" ]; then
        jq -cn --arg account "$entry" --arg root "$root" --arg error "$error" '{account: $account, root: $root, error: $error}'
      else
        jq -c --arg account "$entry" --arg root "$root" '{account: $account, root: $root, snapshot: .}' "$work/snapshot.json"
      fi >> "$work/accounts.jsonl" || {
        printf 'error: cannot record the quota reading for %s\n' "$entry" >&2
        rm -rf "$work"
        return 2
      }
    done <<< "$listed"
  fi

  jq -rs --arg model "$model" --arg provider "$harness" --argjson all "$all" '
    def flat: tostring | gsub("[\t\r\n]"; " ");
    def show($value): ($value // "-") | flat;
    def bare($m): ($m | split("/") | last);
    def applicable($row):
      bare($model) as $b |
      [$row.quotaSemantics.effectiveAvailability[]? | select(
        $all or .scope == "all_models" or .scope == "all_products" or
        ($model != "" and (.scope == ("model:" + $b) or .scope == ("product:" + $b)))
      )];
    "\($provider)-account-quota:",
    (.[] | "  row: \(.account | flat)  root=\(.root | flat)" as $head |
      if .error then "\($head)  uncertainty: \(.error | flat)"
      else
        (if has("lane") then .lane else ([.snapshot.providers[]? | select(.provider == $provider)] | first) end) as $row |
        if $row == null then "\($head)  uncertainty: no \($provider) quota row"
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
  ' "$work/accounts.jsonl" || {
    printf 'error: cannot format the quota readings\n' >&2
    rc=2
  }
  rm -rf "$work"
  return "$rc"
}

# _fm_account_quota_claude_lanes <work-dir> <seconds> <listed>
# The one multi-lane Claude read (header): appends one {account, root, lane}
# or {account, root, error} line per entry to <work-dir>/accounts.jsonl.
# Returns 1, with one error, when a line cannot be recorded.
_fm_account_quota_claude_lanes() {
  local work=$1 seconds=$2 listed=$3 default_root profiles='' entry root profile var read_error=''
  local -a shed=()
  # The path entries become the opted-in profile lanes; `ordinary` is the
  # default lane, which needs no opt-in.
  default_root="${HOME:?HOME is required to measure the ordinary account}/.claude"
  while IFS= read -r entry; do
    case "$entry" in ordinary|*:*) continue ;; esac
    profiles=${profiles:+$profiles:}$entry
  done <<< "$listed"
  for var in $FM_WORKER_ACCOUNT_CLAUDE_SHED; do shed+=(-u "$var"); done
  if fm_run_timed "$seconds" env -u QUOTA_AXI_SNAPSHOT -u QUOTA_AXI_CLAUDE_SWAP \
      -u CLAUDE_CONFIG_DIR "${shed[@]}" QUOTA_AXI_CLAUDE_PROFILES="$profiles" \
      quota-axi --provider claude --json --full > "$work/snapshot.json" 2>/dev/null </dev/null; then
    fm_quota_json_valid < "$work/snapshot.json" || read_error="quota-axi returned an invalid snapshot"
  elif ! fm_quota_json_valid < "$work/snapshot.json"; then
    read_error="quota-axi could not read the declared accounts"
  fi
  while IFS= read -r entry; do
    root=$entry
    [ "$entry" != ordinary ] || root=$default_root
    if [ -n "$read_error" ]; then
      jq -cn --arg account "$entry" --arg root "$root" --arg error "$read_error" '{account: $account, root: $root, error: $error}'
    else
      case "$entry" in
        ordinary) profile=false ;;
        *:*) profile=delimiter ;;
        *) profile=true ;;
      esac
      jq -c --arg account "$entry" --arg root "$root" --arg profile "$profile" --arg profiles "$profiles" '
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
      ' "$work/snapshot.json"
    fi >> "$work/accounts.jsonl" || {
      printf 'error: cannot record the quota reading for %s\n' "$entry" >&2
      return 1
    }
  done <<< "$listed"
}
