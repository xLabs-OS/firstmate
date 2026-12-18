#!/usr/bin/env bash
# Behavior tests for the expected-email gate (config/claude-account-emails):
# fm_worker_account_check in bin/fm-worker-account-lib.sh, which every Claude
# spawn, lead rotation, and floor move runs, and the read-only startup audit in
# bin/fm-bootstrap.sh. A fake claude answers `claude auth status` with the JSON
# the real CLI prints and logs every call; tests/fm-worker-account-live-e2e.test.sh
# proves that JSON against the installed runner, and tests/fm-worker-account.test.sh
# drives the lead rotation through the real spawn.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$ROOT/bin/fm-worker-account-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-account-email)
export HOME="$TMP_ROOT/home"
mkdir -p "$HOME"
unset CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN
FAKEBIN="$TMP_ROOT/bin"
mkdir -p "$FAKEBIN"
# `auth status` prints <root>/status.json and exits with <root>/rc (default 0);
# <root> is CLAUDE_CONFIG_DIR, or $HOME/ordinary-root for the ordinary account.
cat > "$FAKEBIN/claude" <<SH
#!/usr/bin/env bash
root=\${CLAUDE_CONFIG_DIR:-\$HOME/ordinary-root}
printf '%s\n' "\${CLAUDE_CONFIG_DIR-unset}" >> '$TMP_ROOT/calls'
[ "\${1:-} \${2:-}" = "auth status" ] || exit 2
cat "\$root/status.json" 2>/dev/null
exit "\$(cat "\$root/rc" 2>/dev/null || echo 0)"
SH
chmod +x "$FAKEBIN/claude"
export PATH="$FAKEBIN:$PATH"

# slot <dir> <status-json> [<exit>] [<.claude.json email>]
slot() {
  mkdir -p "$1"
  printf '%s\n' "$2" > "$1/status.json"
  printf '%s\n' "${3:-0}" > "$1/rc"
  [ -z "${4:-}" ] || printf '{"oauthAccount":{"emailAddress":"%s"}}\n' "$4" > "$1/.claude.json"
}
map() {  # <config-dir> <row>...
  local dir=$1
  shift
  mkdir -p "$dir"
  printf '%s\n' '# expected emails' "$@" > "$dir/claude-account-emails"
}
# check <entry> <root> <config-dir>: runs the gate once in this shell; sets
# RC, WHY (FM_WORKER_ACCOUNT_CHECK_WHY), OUT (its stderr) and CALLS (claude runs).
check() {
  : > "$TMP_ROOT/calls"
  fm_worker_account_check claude "$1" "$2" claude '' config/claude-account "$3" 2> "$TMP_ROOT/err" >/dev/null
  RC=$?
  WHY=$FM_WORKER_ACCOUNT_CHECK_WHY
  OUT=$(cat "$TMP_ROOT/err")
  CALLS=$(wc -l < "$TMP_ROOT/calls" | tr -d ' ')
}

A="$TMP_ROOT/slot-a"
CFG="$TMP_ROOT/config"

test_no_map_keeps_the_exit_status_check() {
  slot "$A" 'not json at all' 0
  check "$A" "$A" "$TMP_ROOT/no-config"
  [ "$RC" = 0 ] || fail "without config/claude-account-emails the exit status alone must decide: $OUT"
  slot "$A" '{"loggedIn":true,"email":"someone@example.test"}' 1
  check "$A" "$A" "$TMP_ROOT/no-config"
  [ "$RC" = 1 ] || fail "a failing claude auth status must still refuse without the map"
  case "$OUT" in *"pins Claude workers to $A, which is not signed in (claude auth status)"*) ;; *) fail "the old refusal changed: $OUT" ;; esac
  pass "without the map, the sign-in check is the exit status of claude auth status, as before"
}

test_unlisted_entry_keeps_the_exit_status_check() {
  map "$CFG" "$TMP_ROOT/other me@example.test"
  slot "$A" 'not json at all' 0
  check "$A" "$A" "$CFG"
  [ "$RC" = 0 ] || fail "an entry the map does not list must keep the exit-status check: $OUT"
  pass "an entry without a row keeps the exit-status check"
}

test_matching_email_passes_ignoring_case_with_one_call() {
  map "$CFG" "$A Me@Example.test extra fields are ignored"
  slot "$A" '{"loggedIn":true,"email":"me@EXAMPLE.test"}'
  check "$A" "$A" "$CFG"
  [ "$RC" = 0 ] || fail "a slot signed in as its expected email must pass: $OUT"
  [ "$CALLS" = 1 ] || fail "the gate must reuse the one claude auth status call, not add one: $CALLS calls"
  pass "a slot signed in as its expected email passes, ignoring case, on one claude auth status call"
}

test_a_last_row_without_a_newline_still_counts() {
  mkdir -p "$CFG"
  printf '%s' "$A me@example.test" > "$CFG/claude-account-emails"
  slot "$A" '{"loggedIn":true,"email":"other@example.test"}'
  check "$A" "$A" "$CFG"
  [ "$RC" = 1 ] && [ "$WHY" = wrong-account ] || fail "a final row without a newline must still be enforced: $OUT"
  pass "a final row without a trailing newline is still enforced"
}

test_wrong_email_refuses_naming_everything() {
  map "$CFG" "$A me@example.test"
  slot "$A" '{"loggedIn":true,"email":"other@example.test"}'
  check "$A" "$A" "$CFG"
  [ "$RC" = 1 ] || fail "a slot signed in as another account must refuse"
  [ "$WHY" = wrong-account ] || fail "the failure must be named wrong-account, got '$WHY'"
  [ "$OUT" = "error: config/claude-account pins Claude to $A, which config/claude-account-emails expects to be signed in as me@example.test, but it is signed in as other@example.test; nothing was signed out; re-sign it as me@example.test or fix config/claude-account-emails" ] \
    || fail "the refusal must name the setting, entry, expected and actual email: $OUT"
  pass "a slot signed in as another account refuses and names the setting, entry, expected and actual email"
}

test_api_key_root_and_null_email_refuse_without_fallback() {
  map "$CFG" "$A me@example.test"
  slot "$A" '{"loggedIn":true,"authMethod":"api_key_helper","apiKeySource":"apiKeyHelper"}' 0 me@example.test
  check "$A" "$A" "$CFG"
  [ "$RC" = 1 ] && [ "$WHY" = wrong-account ] || fail "an API-key root must refuse even when .claude.json names the expected email: $OUT"
  case "$OUT" in *"signed in with api_key_helper, not a Claude account login"*) ;; *) fail "the refusal must name the login method: $OUT" ;; esac
  slot "$A" '{"loggedIn":true,"email":null}' 0 me@example.test
  check "$A" "$A" "$CFG"
  [ "$RC" = 1 ] || fail "a null email must refuse even when .claude.json names the expected one: $OUT"
  case "$OUT" in *"signed in as an account with no email"*) ;; *) fail "the refusal must say there is no email: $OUT" ;; esac
  pass "an API-key root and a null email refuse; .claude.json cannot vouch for either"
}

test_omitted_email_falls_back_to_claude_json() {
  map "$CFG" "$A me@example.test"
  slot "$A" '{"loggedIn":true,"authMethod":"claude.ai"}' 0 ME@example.test
  check "$A" "$A" "$CFG"
  [ "$RC" = 0 ] || fail "with no email key, a matching .claude.json email must pass: $OUT"
  slot "$A" '{"loggedIn":true}' 0 other@example.test
  check "$A" "$A" "$CFG"
  [ "$RC" = 1 ] || fail "with no email key, a different .claude.json email must refuse"
  case "$OUT" in *"but it is signed in as other@example.test"*) ;; *) fail "the fallback refusal must name the recorded email: $OUT" ;; esac
  pass "only an omitted email on a Claude account login falls back to .claude.json oauthAccount.emailAddress"
}

test_ordinary_reads_the_home_claude_json() {
  map "$CFG" "ordinary me@example.test"
  slot "$HOME/ordinary-root" '{"loggedIn":true}'
  printf '{"oauthAccount":{"emailAddress":"other@example.test"}}\n' > "$HOME/.claude.json"
  check ordinary "" "$CFG"
  [ "$RC" = 1 ] || fail "the ordinary entry must read ~/.claude.json for its fallback"
  grep -qx unset "$TMP_ROOT/calls" || fail "the ordinary check must run with CLAUDE_CONFIG_DIR unset"
  printf '{"oauthAccount":{"emailAddress":"me@example.test"}}\n' > "$HOME/.claude.json"
  check ordinary "" "$CFG"
  [ "$RC" = 0 ] || fail "the ordinary entry must pass when ~/.claude.json names its email: $OUT"
  pass "the ordinary entry runs with CLAUDE_CONFIG_DIR unset and falls back to ~/.claude.json"
}

test_signed_out_and_unreadable_json_refuse() {
  map "$CFG" "$A me@example.test"
  slot "$A" '{"loggedIn":false,"email":null}' 0
  check "$A" "$A" "$CFG"
  [ "$RC" = 1 ] && [ "$WHY" = signed-out ] || fail "loggedIn false must refuse as signed out even with exit 0: $OUT"
  case "$OUT" in *"which is not signed in (claude auth status)"*) ;; *) fail "a signed-out slot must get the sign-in refusal: $OUT" ;; esac
  slot "$A" 'Logged in.' 0
  check "$A" "$A" "$CFG"
  [ "$RC" = 1 ] && [ "$WHY" = wrong-account ] || fail "output without JSON must refuse for a listed entry: $OUT"
  case "$OUT" in *"printed no readable JSON"*) ;; *) fail "the refusal must say the JSON was unreadable: $OUT" ;; esac
  pass "loggedIn false and unreadable output both refuse a listed entry"
}

test_duplicate_rows_refuse() {
  map "$CFG" "$A me@example.test" "$A me@example.test"
  slot "$A" '{"loggedIn":true,"email":"me@example.test"}'
  check "$A" "$A" "$CFG"
  [ "$RC" = 1 ] || fail "two rows for one entry must refuse"
  case "$OUT" in *"has 2 rows for $A"*) ;; *) fail "the refusal must name the duplicate rows: $OUT" ;; esac
  pass "two rows for one entry refuse rather than pick one"
}

test_summary_names_a_wrong_account() {
  local out
  out=$(fm_worker_account_readings_summary "$(printf '%s\t%s\t%s\t\n' "$A" cleared 80)" " $A=wrong-account")
  [ "$out" = "$A 80% left, signed in as another account" ] || fail "the readings summary must name a wrong-account slot: $out"
  pass "a refusal summary names a slot signed in as another account"
}

# bootstrap_home <home>: a minimal home whose config names Claude entries.
bootstrap_home() {
  mkdir -p "$1/config/secondmate-accounts/mate-a" "$1/state"
}
run_bootstrap() {  # <home>
  : > "$TMP_ROOT/calls"
  FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_BOOTSTRAP_NETWORK=skip FM_BOOTSTRAP_DETECT_ONLY=1 \
    bash "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null | grep '^CLAUDE_ACCOUNT_MISMATCH' || true
}

test_bootstrap_reports_only_drifted_entries_without_a_runner() {
  local home="$TMP_ROOT/boot" out drift="$TMP_ROOT/drift" good="$TMP_ROOT/good" free="$TMP_ROOT/free"
  bootstrap_home "$home"
  slot "$drift" '{}' 0 nimad@example.test
  slot "$good" '{}' 0 Work@Example.test
  slot "$free" '{}' 0 anyone@example.test
  printf '{"oauthAccount":{"emailAddress":"me@example.test"}}\n' > "$HOME/.claude.json"
  printf '%s\n' "$drift" > "$home/config/secondmate-accounts/mate-a/claude-account"
  printf '%s\n' ordinary > "$home/config/claude-account"
  printf '%s\n' "$drift" ordinary "$good" > "$home/config/secondmate-claude-accounts"
  printf '%s\n' "$good" "$free" > "$home/config/worker-claude-accounts"
  out=$(run_bootstrap "$home")
  [ -z "$out" ] || fail "bootstrap must stay silent without config/claude-account-emails: $out"
  map "$home/config" "ordinary me@example.test" "$drift neemaad@example.test" "$good work@example.test"
  out=$(run_bootstrap "$home")
  [ "$out" = "CLAUDE_ACCOUNT_MISMATCH: $drift (secondmate-accounts/mate-a/claude-account) expects neemaad@example.test, but its .claude.json records nimad@example.test; launches on it refuse until it is re-signed as neemaad@example.test" ] \
    || fail "bootstrap must report exactly the drifted entry, once, naming where it is configured: $out"
  [ ! -s "$TMP_ROOT/calls" ] || fail "the startup audit must not start claude: $(cat "$TMP_ROOT/calls")"
  rm -f "$drift/.claude.json"
  out=$(run_bootstrap "$home")
  case "$out" in *"but its .claude.json records no account;"*) ;; *) fail "a slot with no recorded account must be reported: $out" ;; esac
  pass "the startup audit reports each drifted entry once, from .claude.json alone, and only with the map"
}

fm_test_run \
  test_no_map_keeps_the_exit_status_check \
  test_unlisted_entry_keeps_the_exit_status_check \
  test_matching_email_passes_ignoring_case_with_one_call \
  test_a_last_row_without_a_newline_still_counts \
  test_wrong_email_refuses_naming_everything \
  test_api_key_root_and_null_email_refuse_without_fallback \
  test_omitted_email_falls_back_to_claude_json \
  test_ordinary_reads_the_home_claude_json \
  test_signed_out_and_unreadable_json_refuse \
  test_duplicate_rows_refuse \
  test_summary_names_a_wrong_account \
  test_bootstrap_reports_only_drifted_entries_without_a_runner
