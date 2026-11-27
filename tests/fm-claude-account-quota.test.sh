#!/usr/bin/env bash
# Behavior tests for bin/fm-claude-account-quota.sh: every account declared in
# config/claude-accounts is measured in one multi-lane read, each entry binds
# to its own login's lane, and its quota facts and uncertainty are printed,
# never a choice.
#
# A fake quota-axi answers the way the real multi-profile read does: one lane
# for the default login (~/.claude) when it holds a credential, and one for
# each QUOTA_AXI_CLAUDE_PROFILES directory that does, each lane's numbers coming
# from <dir>/quota.json and its accountLocator naming <dir>. It logs the
# environment and arguments of every read.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-account-quota)
TOOL="$ROOT/bin/fm-claude-account-quota.sh"

# new_case <name> -> sets CASE HOME_DIR FAKEBIN
new_case() {
  CASE="$TMP_ROOT/$1"
  HOME_DIR="$CASE/home"
  FAKEBIN="$CASE/fakebin"
  mkdir -p "$HOME_DIR/config" "$FAKEBIN" "$CASE/user-home"
  cat > "$FAKEBIN/quota-axi" <<'SH'
#!/usr/bin/env bash
printf '%s %s %s %s\n' "${CLAUDE_CONFIG_DIR-unset}" "${QUOTA_AXI_SNAPSHOT-unset}" \
  "${QUOTA_AXI_CLAUDE_PROFILES-unset}" "$*" >> "$FM_TEST_CASE/reads"
[ -z "${FM_TEST_QUOTA_FAIL:-}" ] || exit 1
rc=0 n=0
IFS=: read -r -a dirs <<< "${QUOTA_AXI_CLAUDE_PROFILES:-}"
for dir in "$HOME/.claude" "${dirs[@]}"; do
  [ -z "$dir" ] || [ ! -f "$dir/sleep" ] || sleep "$(cat "$dir/sleep")"
done
lane() {  # <dir>
  [ -f "$1/quota.json" ] || return 0
  [ ! -f "$1/exit-1" ] || rc=1
  n=$((n + 1))
  jq -c --arg path "$1" --arg key "profile:$n" \
    '.providers[0] + {accountKey: $key, accountLocator: {kind: "config-dir", path: $path}}' "$1/quota.json"
}
{
  lane "$HOME/.claude"
  for dir in "${dirs[@]}"; do [ -z "$dir" ] || lane "$dir"; done
} | jq -s '{schemaVersion: 6, providers: .}'
exit "$rc"
SH
  chmod +x "$FAKEBIN/quota-axi"
}

# account <dir> <all_models-percent> <all_models-spendPriority> [runway] [model-scope-spendPriority] [usableRunwaySeconds]
# A Claude login whose lane reports these numbers.
account() {
  local dir=$1 pct=$2 sp=$3 runway=${4:-through_reset} model_sp=${5:-} seconds=${6:-}
  mkdir -p "$dir"
  jq -n --argjson pct "$pct" --argjson sp "$sp" --arg runway "$runway" --arg model_sp "$model_sp" --arg seconds "$seconds" '{
    schemaVersion: 5,
    providers: [{
      provider: "claude",
      quotaSemantics: {
        status: "known",
        effectiveAvailability: ([
          {scope: "all_models", status: "known", effectivePercentRemaining: $pct,
           runway: ({status: $runway} + (if $seconds == "" then {} else {usableRunwaySeconds: ($seconds | tonumber), projectionConfidence: "established"} end)),
           selection: {spendPriority: $sp}}
        ] + (if $model_sp == "" then [] else [
          {scope: "model:opus", status: "known", effectivePercentRemaining: 50,
           runway: {status: "through_reset"}, selection: {spendPriority: ($model_sp | tonumber)}}
        ] end))
      }
    }]
  }' > "$dir/quota.json"
}

# rate_limited_account <dir>: a root whose read the vendor rate-limits, which
# quota-axi reports with exit 1 and a snapshot naming that state.
rate_limited_account() {
  mkdir -p "$1"
  jq -n '{
    schemaVersion: 5,
    providers: [{
      provider: "claude",
      state: {status: "rate_limited", error: "Claude quota endpoint rate limited"},
      quotaSemantics: {status: "unknown", effectiveAvailability: []}
    }]
  }' > "$1/quota.json"
  : > "$1/exit-1"
}

# RUN_ENV holds extra space-separated NAME=value pairs for the tool's environment.
run_tool() {
  # shellcheck disable=SC2086  # RUN_ENV is split into separate assignments.
  env -i HOME="$CASE/user-home" PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" FM_TEST_CASE="$CASE" \
    QUOTA_AXI_SNAPSHOT="$CASE/shared-fixture.json" CLAUDE_CONFIG_DIR="$CASE/ambient" \
    CLAUDE_CODE_OAUTH_TOKEN=ambient-token ${FM_TEST_QUOTA_FAIL:+FM_TEST_QUOTA_FAIL=1} ${RUN_ENV:-} "$TOOL" "$@" 2>&1
}

assert_no_choice() {
  assert_not_contains "$1" "--account" "the tool must not print a chosen account"
  assert_not_contains "$1" "status: " "the tool must not print a verdict status"
  assert_not_contains "$1" "eligible" "the tool must not judge eligibility"
}

test_two_accounts_print_their_own_rows() {
  local out rc
  new_case two
  account "$CASE/a" 70 0.2
  account "$CASE/b" 60 0.5
  printf '%s\n%s\n' "$CASE/a" "$CASE/b" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool); rc=$?
  expect_code 0 "$rc" "measuring two declared accounts should succeed: $out"
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=all_models  status=known  remaining=70%  spendPriority=0.2  runway=through_reset" "account a's own row should be shown"
  assert_contains "$out" "row: $CASE/b  root=$CASE/b  scope=all_models  status=known  remaining=60%  spendPriority=0.5  runway=through_reset" "account b's own row should be shown"
  assert_no_choice "$out"
  assert_grep "unset unset $CASE/a:$CASE/b --provider claude --json --full" "$CASE/reads" \
    "both accounts should be read in one call as opted-in profile lanes, with no ambient config dir or fixture"
  [ "$(wc -l < "$CASE/reads" | tr -d ' ')" = 1 ] || fail "the declared accounts must be read in exactly one call"
  pass "each declared account prints its own lane's quota row from one read"
}

test_the_model_scope_is_printed() {
  local out
  new_case model
  account "$CASE/a" 70 0.2 through_reset 0.9
  printf '%s\n' "$CASE/a" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool --model opus)
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=all_models  status=known  remaining=70%  spendPriority=0.2" "the all_models scope applies to the model"
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=model:opus  status=known  remaining=50%  spendPriority=0.9" "the model scope should be printed"
  out=$(run_tool)
  assert_not_contains "$out" "scope=model:opus" "a model scope does not apply without --model"
  out=$(run_tool --all-scopes)
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  scope=model:opus  status=known  remaining=50%  spendPriority=0.9" "--all-scopes must print every scope"
  assert_no_choice "$out"
  pass "a model-specific scope is printed only for that model, or with --all-scopes"
}

test_exhausted_and_unreadable_accounts_print_facts() {
  local out
  new_case gates
  account "$CASE/spent" 0 0.9
  account "$CASE/dry" 40 0.8 exhausted_now
  mkdir -p "$CASE/unread"
  printf '%s\n' "$CASE/spent" "$CASE/dry" "$CASE/unread" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $CASE/spent  root=$CASE/spent  scope=all_models  status=known  remaining=0%  spendPriority=0.9  runway=through_reset" "a 0% account prints its facts"
  assert_contains "$out" "row: $CASE/dry  root=$CASE/dry  scope=all_models  status=known  remaining=40%  spendPriority=0.8  runway=exhausted_now" "an exhausted account prints its runway"
  assert_contains "$out" "row: $CASE/unread  root=$CASE/unread  uncertainty: quota-axi reported no lane for this login (no stored credential it could find)" "an unreadable account is disclosed uncertainty"
  assert_no_choice "$out"
  pass "exhausted, 0%, and unreadable accounts print facts and uncertainty without a verdict"
}

test_the_claude_read_timeout_is_honored() {
  local out
  new_case timeout
  account "$CASE/slow" 70 0.2
  printf '3\n' > "$CASE/slow/sleep"
  printf '%s\n' "$CASE/slow" > "$HOME_DIR/config/claude-accounts"
  out=$(RUN_ENV="FM_CLAUDE_ACCOUNT_QUOTA_SECONDS=1" run_tool)
  assert_contains "$out" "row: $CASE/slow  root=$CASE/slow  uncertainty: quota-axi could not read the declared accounts" \
    "a read slower than FM_CLAUDE_ACCOUNT_QUOTA_SECONDS should be cut off as unreadable"
  out=$(RUN_ENV="FM_CLAUDE_ACCOUNT_QUOTA_SECONDS=1 FM_ACCOUNT_QUOTA_SECONDS=10" run_tool)
  assert_contains "$out" "row: $CASE/slow  root=$CASE/slow  scope=all_models  status=known  remaining=70%" \
    "FM_ACCOUNT_QUOTA_SECONDS should take precedence over FM_CLAUDE_ACCOUNT_QUOTA_SECONDS"
  pass "FM_CLAUDE_ACCOUNT_QUOTA_SECONDS bounds a Claude read unless FM_ACCOUNT_QUOTA_SECONDS overrides it"
}

test_projected_runway_prints_its_seconds() {
  local out
  new_case runway
  account "$CASE/long" 80 0.4 projected_exhaustion "" 241920
  account "$CASE/short" 30 0.9 projected_exhaustion "" 2700
  account "$CASE/unknown" 50 0.5 projected_exhaustion
  printf '%s\n' "$CASE/long" "$CASE/short" "$CASE/unknown" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $CASE/long  root=$CASE/long  scope=all_models  status=known  remaining=80%  spendPriority=0.4  runway=projected_exhaustion  usableRunwaySeconds=241920  confidence=established" \
    "a projected exhaustion should carry its runway seconds"
  assert_contains "$out" "row: $CASE/short  root=$CASE/short  scope=all_models  status=known  remaining=30%  spendPriority=0.9  runway=projected_exhaustion  usableRunwaySeconds=2700  confidence=established" \
    "each account should carry its own runway seconds"
  assert_contains "$out" "row: $CASE/unknown  root=$CASE/unknown  scope=all_models  status=known  remaining=50%  spendPriority=0.5  runway=projected_exhaustion  usableRunwaySeconds=-" \
    "a projection without seconds should show that it is missing"
  assert_not_contains "$out" "runway=through_reset  usableRunwaySeconds" "through_reset carries no runway seconds"
  assert_no_choice "$out"
  pass "a projected exhaustion prints each account's own runway seconds and confidence without a verdict"
}

test_a_rate_limited_account_names_the_vendor_reason() {
  local out
  new_case rate-limited
  rate_limited_account "$CASE/limited"
  printf '%s\n' "$CASE/limited" > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: $CASE/limited  root=$CASE/limited  uncertainty: quota unknown (rate_limited: Claude quota endpoint rate limited)" \
    "a rate-limited read should keep quota-axi's own reason, not report an unreadable account"
  assert_not_contains "$out" "could not read" "a rate-limited snapshot is not an unreadable root"
  assert_no_choice "$out"
  pass "a rate-limited account names the vendor's reason"
}

test_ordinary_is_measured_from_the_default_root() {
  local out
  new_case ordinary
  account "$CASE/user-home/.claude" 50 0.3
  printf 'ordinary\n' > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool)
  assert_contains "$out" "row: ordinary  root=$CASE/user-home/.claude  scope=all_models  status=known  remaining=50%  spendPriority=0.3" "the ordinary account should be measurable"
  assert_no_choice "$out"
  assert_grep "unset unset  --provider claude --json --full" "$CASE/reads" \
    "ordinary should be read as the default lane, with CLAUDE_CONFIG_DIR unset and no profile opt-in"
  pass "ordinary is measured from the default login's lane"
}

test_a_failed_read_leaves_every_account_unmeasured() {
  local out
  new_case failed-read
  account "$CASE/a" 70 0.2
  printf '%s\n' "$CASE/a" > "$HOME_DIR/config/claude-accounts"
  out=$(FM_TEST_QUOTA_FAIL=1 run_tool)
  assert_contains "$out" "row: $CASE/a  root=$CASE/a  uncertainty: quota-axi could not read the declared accounts" \
    "a failed read must leave the account unmeasured"
  pass "a failed read leaves every declared account unmeasured"
}

test_leads_measures_the_lead_list() {
  local out rc
  new_case leads
  account "$CASE/worker" 70 0.2
  account "$CASE/lead" 40 0.5
  printf '%s\n' "$CASE/worker" > "$HOME_DIR/config/claude-accounts"
  printf '%s\n' "$CASE/lead" > "$HOME_DIR/config/secondmate-claude-accounts"
  out=$(run_tool --leads); rc=$?
  expect_code 0 "$rc" "measuring the lead list should succeed: $out"
  assert_contains "$out" "row: $CASE/lead  root=$CASE/lead  scope=all_models  status=known  remaining=40%" "--leads must measure the lead list"
  assert_not_contains "$out" "$CASE/worker" "--leads must not measure the worker list"
  rm "$HOME_DIR/config/secondmate-claude-accounts"
  out=$(run_tool --leads); rc=$?
  expect_code 2 "$rc" "an absent lead list must refuse"
  assert_contains "$out" "declares no config/secondmate-claude-accounts" "the refusal should name the lead list"
  pass "--leads measures config/secondmate-claude-accounts and nothing else"
}

test_workers_measures_the_floor_list() {
  local out rc
  new_case workers
  account "$CASE/spawn" 70 0.2
  account "$CASE/move" 30 0.5
  printf '%s\n' "$CASE/spawn" > "$HOME_DIR/config/claude-accounts"
  printf '%s\n' "$CASE/move" > "$HOME_DIR/config/worker-claude-accounts"
  out=$(run_tool --workers); rc=$?
  expect_code 0 "$rc" "measuring the worker floor list should succeed: $out"
  assert_contains "$out" "row: $CASE/move  root=$CASE/move  scope=all_models  status=known  remaining=30%" "--workers must measure the worker floor list"
  assert_not_contains "$out" "$CASE/spawn" "--workers must not measure the spawn list"
  rm "$HOME_DIR/config/worker-claude-accounts"
  out=$(run_tool --workers); rc=$?
  expect_code 2 "$rc" "an absent worker floor list must refuse"
  assert_contains "$out" "declares no config/worker-claude-accounts" "the refusal should name the worker floor list"
  pass "--workers measures config/worker-claude-accounts and nothing else"
}

test_absent_or_malformed_lists_refuse() {
  local out rc
  new_case refuse
  out=$(run_tool); rc=$?
  expect_code 2 "$rc" "an absent list must refuse"
  assert_contains "$out" "declares no config/claude-accounts" "the refusal should name the missing list"
  printf 'relative\n' > "$HOME_DIR/config/claude-accounts"
  out=$(run_tool); rc=$?
  expect_code 2 "$rc" "a malformed list must refuse"
  assert_contains "$out" "config/claude-accounts must hold one account per line" "the refusal should name the format"
  assert_absent "$CASE/reads" "a refused list must not read any quota"
  pass "an absent or malformed list refuses before any quota read"
}

test_two_accounts_print_their_own_rows
test_the_model_scope_is_printed
test_exhausted_and_unreadable_accounts_print_facts
test_the_claude_read_timeout_is_honored
test_projected_runway_prints_its_seconds
test_a_rate_limited_account_names_the_vendor_reason
test_ordinary_is_measured_from_the_default_root
test_a_failed_read_leaves_every_account_unmeasured
test_leads_measures_the_lead_list
test_workers_measures_the_floor_list
test_absent_or_malformed_lists_refuse

echo "# all fm-claude-account-quota tests passed"
