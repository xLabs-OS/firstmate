#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016
# Behavior tests for the vault-guard PreToolUse seatbelt (docs/vault-guard.md).
#
# bin/fm-vault-command-policy.mjs is the single owner of the block/allow
# decision; it reuses the shell classifier owned by bin/fm-arm-command-policy.mjs.
# bin/fm-vault-pretool-check.sh is the stable transport driving every harness
# entry form; bin/fm-secrets-names.sh is the sanctioned names-only wrapper.
# This suite proves the decision matrix with per-row reason codes, the
# harness-output shaping including the Cursor duplicate dedupe, the fail-open
# transport behavior, the prefilter fast path, the wrapper's structural
# names-only output contract, and the task-worker hooks bin/fm-spawn.sh
# installs: each generated hook, plugin, or extension is driven with a real
# deny and allow payload against a fake tmux backend. The tracked primary
# registrations are exercised by tests/fm-primary-hook-scope.test.sh. No
# harness is spawned; live evidence lives in docs/vault-guard.md.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

fm_git_identity fmtest fmtest@example.invalid
TMP_ROOT=$(fm_test_tmproot fm-vault-guard)
export NODE_NO_WARNINGS=1

CHECK="$ROOT/bin/fm-vault-pretool-check.sh"
POLICY="$ROOT/bin/fm-vault-command-policy.mjs"
WRAPPER="$ROOT/bin/fm-secrets-names.sh"

# --- full cross-harness acceptance matrix ----------------------------------

MATRIX_IDS=()
MATRIX_EXPECTED=()
MATRIX_COMMANDS=()

matrix_case() {
  MATRIX_IDS+=("$1")
  MATRIX_EXPECTED+=("$2")
  MATRIX_COMMANDS+=("$3")
}

# DENY vault-secret-print: value-printing infisical forms.
matrix_case P01 vault-secret-print 'infisical secrets'
matrix_case P02 vault-secret-print 'infisical export --env=prod'
matrix_case P03 vault-secret-print 'infisical secrets get DB_URL --plain'
matrix_case P04 vault-secret-print 'infisical'
matrix_case P05 vault-secret-print 'sudo infisical secrets'
matrix_case P06 vault-secret-print '/opt/homebrew/bin/infisical secrets'
matrix_case P07 vault-secret-print 'X=$(infisical secrets get A)'
matrix_case P08 vault-secret-print 'sh -c "infisical export"'
matrix_case P09 vault-secret-print 'eval "infisical secrets"'
matrix_case P10 vault-secret-print '(infisical export) > /tmp/x'
matrix_case P11 vault-secret-print 'infisical run -- infisical secrets'
matrix_case P12 vault-secret-print 'echo before; infisical secrets | tee out'
matrix_case P13 vault-secret-print 'infisical secrets --env dev'

# DENY vault-run-dump: an allowed run whose child dumps the injected env.
matrix_case R01 vault-run-dump 'infisical run -- env'
matrix_case R02 vault-run-dump 'infisical run -- printenv'
matrix_case R03 vault-run-dump 'infisical run -- set'
matrix_case R04 vault-run-dump 'infisical run --env dev -- printenv'
matrix_case R05 vault-run-dump 'infisical run -- sudo env'
matrix_case R06 vault-run-dump 'infisical run -- xargs env'
matrix_case R07 vault-run-dump "infisical run -- sh -c 'echo \$DATABASE_URL'"
matrix_case R08 vault-run-dump "infisical run -- sh -c 'export'"
matrix_case R09 vault-run-dump 'infisical run --command "printenv"'
matrix_case R10 vault-run-dump 'infisical run -- echo $HOME'
matrix_case R11 vault-run-dump "infisical run -- echo '\$FOO'"
matrix_case R12 vault-run-dump "infisical run --command 'sh -c \"printenv\"'"
matrix_case R13 vault-run-dump 'infisical run -cprintenv'
matrix_case R14 vault-run-dump 'infisical run -- builtin export'
matrix_case R15 vault-run-dump 'infisical run -- sh -c "builtin export"'
matrix_case R16 vault-run-dump 'infisical run -- nice -n 1 printenv'
matrix_case R17 vault-run-dump 'infisical run -- nice -n 1 env FOO=1 printenv'
matrix_case R18 vault-run-dump 'infisical run -- stdbuf -oL printenv'
matrix_case R19 vault-run-dump 'infisical run -- xargs -I {} printenv'

# DENY unclassifiable-vault-command: fail closed around the token.
matrix_case U01 unclassifiable-vault-command 'xargs infisical secrets'
matrix_case U02 unclassifiable-vault-command 'for f in 1; do infisical secrets; done'
matrix_case U03 unclassifiable-vault-command 'infisical secrets "unclosed'
matrix_case U04 unclassifiable-vault-command 'VAR="infisical secrets"; bash -c "$VAR"'
matrix_case U05 unclassifiable-vault-command 'watch infisical secrets'
matrix_case U06 unclassifiable-vault-command 'nice infisical export'
matrix_case U07 unclassifiable-vault-command 'infisical $SUB'
matrix_case U08 unclassifiable-vault-command 'infisical run --command "$CMD"'
matrix_case U09 unclassifiable-vault-command 'time infisical secrets'
matrix_case U10 unclassifiable-vault-command 'infisical run -- SH -c "printenv"'
matrix_case U11 unclassifiable-vault-command 'infisical run -- nice --unknown printenv'

# DENY, case variance: macOS's default filesystem executes these for real.
matrix_case C01 vault-secret-print 'Infisical secrets'
matrix_case C02 vault-secret-print 'INFISICAL export'

# DENY, native Windows executable names.
matrix_case W01 vault-secret-print 'infisical.exe secrets'
matrix_case W02 vault-secret-print 'C:/Tools/Infisical.EXE export'
matrix_case W03 vault-secret-print "'C:\\Tools\\infisical.exe' secrets"
matrix_case W04 vault-secret-print 'infisical run -- infisical.exe secrets'
matrix_case W05 vault-secret-print 'bash.exe -c "infisical secrets"'
matrix_case W06 vault-run-dump 'infisical run -- printenv.exe'
matrix_case W07 vault-run-dump 'infisical run -- C:/msys64/usr/bin/bash.exe -c "printenv"'

# DENY, shell options that take an argument before the -c payload.
matrix_case O01 vault-secret-print 'bash -o pipefail -c "infisical secrets"'
matrix_case O02 vault-secret-print 'bash -eo pipefail -c "infisical export"'
matrix_case O03 vault-secret-print 'bash --rcfile /dev/null -c "infisical secrets"'
matrix_case O04 vault-run-dump 'infisical run -- bash -o pipefail -c "printenv"'

# ALLOW: the injection form, setup forms, the wrapper, and data mentions.
matrix_case A01 allow 'infisical run --env=dev -- npm run dev'
matrix_case A02 allow 'infisical run --env dev -- node server.js'
matrix_case A03 allow 'infisical run -c "npm start"'
matrix_case A04 allow 'infisical run --command "npm install && npm test"'
matrix_case A05 allow 'infisical run -- env node server.js'
matrix_case A06 allow 'infisical run -- echo hello'
matrix_case A07 allow 'infisical login'
matrix_case A08 allow 'infisical init'
matrix_case A09 allow 'infisical --help'
matrix_case A10 allow 'infisical --version'
matrix_case A11 allow 'infisical secrets --help'
matrix_case A12 allow 'bin/fm-secrets-names.sh --projectId x --env dev'
matrix_case A13 allow 'echo "infisical secrets"'
matrix_case A14 allow 'grep -rn infisical docs/'
matrix_case A15 allow 'bash -c "infisical run -- npm start"'
matrix_case A16 allow 'git status'
matrix_case A17 allow 'npm install infisical-sdk'
matrix_case A18 allow 'infisical run --watch -- npm run dev'
matrix_case A19 allow 'command -v infisical'
matrix_case A20 allow 'Infisical run -- npm start'
matrix_case A21 allow 'infisical run -- watch -n 5 npm test'
matrix_case A22 allow 'infisical.exe run -- npm start'

MATRIX_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-vault-policy-matrix.XXXXXX")
FM_TEST_CLEANUP_DIRS+=("$MATRIX_TMP")

MATRIX_ENTRY_FORMS=(codex claude cursor agy grok opencode pi)

run_matrix_entry() {
  local id=$1 expected=$2 entry=$3 cmd=$4 payload out_file err_file rc
  out_file="$MATRIX_TMP/$id-$entry.out"
  err_file="$MATRIX_TMP/$id-$entry.err"

  case "$entry" in
    codex)
      payload=$(jq -cn --arg command "$cmd" '{tool_name:"Bash",tool_input:{command:$command}}')
      printf '%s' "$payload" | "$CHECK" >"$out_file" 2>"$err_file"
      rc=$?
      ;;
    claude)
      payload=$(jq -cn --arg command "$cmd" '{tool_name:"Bash",tool_input:{command:$command}}')
      printf '%s' "$payload" | "$CHECK" --claude >"$out_file" 2>"$err_file"
      rc=$?
      ;;
    cursor)
      payload=$(jq -cn --arg command "$cmd" '{cursor_version:"1.0.0",tool_name:"Shell",tool_input:{command:$command}}')
      printf '%s' "$payload" | "$CHECK" --cursor >"$out_file" 2>"$err_file"
      rc=$?
      ;;
    agy)
      payload=$(jq -cn --arg command "$cmd" '{toolCall:{name:"run_command",args:{CommandLine:$command}}}')
      printf '%s' "$payload" | "$CHECK" --agy >"$out_file" 2>"$err_file"
      rc=$?
      ;;
    grok)
      payload=$(jq -cn --arg command "$cmd" '{toolName:"run_terminal_command",toolInput:{command:$command}}')
      printf '%s' "$payload" | "$CHECK" >"$out_file" 2>"$err_file"
      rc=$?
      ;;
    opencode|pi)
      "$CHECK" --command "$cmd" >"$out_file" 2>"$err_file"
      rc=$?
      ;;
    *)
      fail "unknown matrix entry form: $entry"
      ;;
  esac

  if [ "$expected" = allow ]; then
    [ "$rc" -eq 0 ] || fail "$id via $entry must allow, got exit $rc: $(cat "$err_file")"
    [ ! -s "$out_file" ] || fail "$id via $entry allow must leave stdout empty: $(cat "$out_file")"
    [ ! -s "$err_file" ] || fail "$id via $entry allow must leave stderr empty: $(cat "$err_file")"
    return
  fi

  case "$entry" in
    cursor)
      [ "$rc" -eq 0 ] || fail "$id via cursor deny must exit 0 (Cursor reads the object), got exit $rc"
      jq -e --arg code "$expected" '.permission == "deny" and (.user_message | test("\\[" + $code + "\\]"))' "$out_file" >/dev/null 2>&1 \
        || fail "$id via cursor deny must carry permission=deny and the $expected reason code on stdout: $(cat "$out_file")"
      return
      ;;
    agy)
      [ "$rc" -eq 0 ] || fail "$id via agy deny must exit 0 (Antigravity reads the object), got exit $rc"
      jq -e --arg code "$expected" '.decision == "deny" and (.reason | test("\\[" + $code + "\\]"))' "$out_file" >/dev/null 2>&1 \
        || fail "$id via agy deny must carry decision=deny and the $expected reason code on stdout: $(cat "$out_file")"
      return
      ;;
  esac
  [ "$rc" -eq 2 ] || fail "$id via $entry must deny, got exit $rc"
  jq -e --arg code "$expected" '.hookSpecificOutput.permissionDecision == "deny" and (.systemMessage | test("\\[" + $code + "\\]"))' "$err_file" >/dev/null 2>&1 \
    || fail "$id via $entry deny must carry the $expected reason code on stderr: $(cat "$err_file")"
  if [ "$entry" = claude ]; then
    [ ! -s "$out_file" ] || fail "$id via claude deny must leave stdout empty: $(cat "$out_file")"
  elif [ "$entry" = grok ]; then
    jq -e '.decision == "deny"' "$out_file" >/dev/null 2>&1 \
      || fail "$id via grok deny must carry decision=deny on stdout: $(cat "$out_file")"
  fi
}

test_full_acceptance_matrix() {
  local i entry
  for ((i = 0; i < ${#MATRIX_IDS[@]}; i++)); do
    for entry in "${MATRIX_ENTRY_FORMS[@]}"; do
      run_matrix_entry "${MATRIX_IDS[$i]}" "${MATRIX_EXPECTED[$i]}" "$entry" "${MATRIX_COMMANDS[$i]}"
    done
  done
  pass "vault-guard acceptance matrix: ${#MATRIX_IDS[@]} cases x ${#MATRIX_ENTRY_FORMS[@]} harness entry forms, block/allow and reason codes all correct"
}

# Cursor also loads .claude/settings.json, so the Claude-registered copy of the
# hook sees every Cursor payload too. Only the --cursor registration decides; the
# duplicate must allow silently so one command never yields two verdicts.
test_cursor_duplicate_allows_without_reclassifying() {
  local payload out rc
  payload=$(jq -cn '{cursor_version:"1.0.0",tool_name:"Shell",tool_input:{command:"infisical secrets"}}')
  out=$(printf '%s' "$payload" | "$CHECK" --claude 2>&1); rc=$?
  expect_code 0 "$rc" "the Claude-settings duplicate of a Cursor payload must allow"
  [ -z "$out" ] || fail "the Claude-settings duplicate of a Cursor payload must be silent: $out"
  out=$(printf '%s' "$payload" | "$CHECK" 2>&1); rc=$?
  expect_code 0 "$rc" "an unmarked Cursor payload must allow"
  [ -z "$out" ] || fail "an unmarked Cursor payload must be silent: $out"
  out=$(printf '%s' "$payload" | "$CHECK" --cursor 2>/dev/null); rc=$?
  expect_code 0 "$rc" "the Cursor registration must answer with exit 0"
  printf '%s' "$out" | jq -e '.permission == "deny"' >/dev/null 2>&1 \
    || fail "the Cursor registration must still deny the same payload: $out"
  pass "vault-guard: the Claude-settings duplicate Cursor loads allows; the Cursor registration decides"
}

# --- fail-open transport behavior ------------------------------------------

test_fail_open_empty_stdin() {
  local out rc
  out=$("$CHECK" < /dev/null 2>&1); rc=$?
  expect_code 0 "$rc" "transport must exit 0 on empty stdin"
  [ -z "$out" ] || fail "transport produced output on empty stdin: $out"
  pass "vault-guard: fails open on empty stdin"
}

test_fail_open_unparseable_json() {
  local out rc
  out=$(printf 'not json at all' | "$CHECK" 2>&1); rc=$?
  expect_code 0 "$rc" "transport must exit 0 on unparseable stdin JSON"
  [ -z "$out" ] || fail "transport produced output on unparseable JSON: $out"
  pass "vault-guard: fails open on unparseable stdin JSON"
}

test_fail_open_missing_node() {
  local fakebin tool tool_path out rc
  fakebin=$(fm_fakebin "$TMP_ROOT/nonode")
  for tool in bash sh dirname cat printf sed tr jq; do
    tool_path=$(command -v "$tool") || continue
    ln -s "$tool_path" "$fakebin/$tool"
  done
  # node deliberately absent from this PATH.
  out=$(PATH="$fakebin" "$CHECK" --command 'infisical secrets' 2>&1); rc=$?
  expect_code 0 "$rc" "transport must fail open when node is unavailable"
  [ -z "$out" ] || fail "transport produced output without node: $out"
  pass "vault-guard: fails open (never blocks) when node is missing"
}

test_fail_open_missing_jq_on_stdin() {
  local fakebin tool tool_path out rc
  fakebin=$(fm_fakebin "$TMP_ROOT/nojq")
  for tool in bash sh dirname cat printf sed tr node; do
    tool_path=$(command -v "$tool") || continue
    ln -s "$tool_path" "$fakebin/$tool"
  done
  # jq deliberately absent: the stdin transport cannot extract the command.
  out=$(printf '{"tool_input":{"command":"infisical secrets"}}' | PATH="$fakebin" "$CHECK" 2>&1); rc=$?
  expect_code 0 "$rc" "stdin transport must fail open when jq is unavailable"
  [ -z "$out" ] || fail "transport produced output without jq on the stdin path: $out"
  pass "vault-guard: fails open on the stdin path when jq is missing"
}

# --- prefilter fast path ----------------------------------------------------

test_prefilter_skips_node_without_infisical_substring() {
  local fakebin marker tool tool_path out rc
  fakebin=$(fm_fakebin "$TMP_ROOT/prefilter-fake")
  marker="$TMP_ROOT/prefilter-node-called"
  for tool in bash sh dirname cat printf sed tr jq; do
    tool_path=$(command -v "$tool") || continue
    ln -s "$tool_path" "$fakebin/$tool"
  done
  cat > "$fakebin/node" <<EOF
#!/usr/bin/env bash
: > "$marker"
exit 0
EOF
  chmod +x "$fakebin/node"
  # No infisical substring: the prefilter must fast-allow before the policy
  # runtime is ever consulted.
  out=$(PATH="$fakebin" "$CHECK" --command 'bin/fm-secrets-names.sh --projectId x --env dev' 2>&1); rc=$?
  expect_code 0 "$rc" "prefilter must fast-allow a command with no infisical substring"
  [ -z "$out" ] || fail "prefilter fast-allow produced output: $out"
  [ ! -e "$marker" ] || fail "prefilter fast-allow still invoked the node policy owner"
  pass "vault-guard: prefilter fast-allows (skips node) when no infisical substring is present"
}

test_prefilter_delegates_quote_split_token() {
  local out rc
  out=$("$CHECK" --command 'in"fisical" secrets' 2>&1); rc=$?
  expect_code 2 "$rc" "a quote-split infisical token must still reach the policy and deny"
  assert_contains "$out" '[vault-secret-print]' "quote-split deny must carry the reason code"
  pass "vault-guard: prefilter strict superset delegates quote-split tokens"
}

# --- policy CLI contract ----------------------------------------------------

test_policy_cli_direct() {
  [ "$(node "$POLICY" --command 'infisical secrets' | cut -f1)" = deny ] \
    || fail "policy CLI must deny a bare infisical secrets"
  [ "$(node "$POLICY" --command 'infisical run -- npm start')" = allow ] \
    || fail "policy CLI must allow the injection form"
  [ "$(node "$POLICY" --command 'infisical run -- env' | cut -f2)" = vault-run-dump ] \
    || fail "policy CLI must code a run env dump as vault-run-dump"
  [ "$(node "$POLICY")" = allow ] \
    || fail "policy CLI must allow when no command is supplied"
  pass "vault-guard: fm-vault-command-policy.mjs CLI honors the deny/allow output contract"
}

# --- names-only wrapper -----------------------------------------------------

make_wrapper_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/infisical" <<'EOF'
#!/usr/bin/env bash
case "${FAKE_SHAPE:-array}" in
  array) printf '[{"key":"DB_URL","value":"postgres://secret-value-1"},{"key":"API_KEY","value":"sk-secret-value-2"}]' ;;
  object) printf '{"DB_URL":"postgres://secret-value-1","API_KEY":"sk-secret-value-2"}' ;;
  empty-array) printf '[]' ;;
  empty-object) printf '{}' ;;
  mixed) printf '[{"key":"GOOD","value":"v"},{"noKey":true}]' ;;
  nested) printf '{"secrets":[{"key":"DB_URL","value":"secret-value-1"}],"meta":{}}' ;;
  array-value) printf '{"DB_URL":[]}' ;;
  object-value) printf '{"DB_URL":{}}' ;;
  number-value) printf '{"DB_URL":1}' ;;
  null-value) printf '{"DB_URL":null}' ;;
  garbage) printf 'DB_URL=secret-value-1\nAPI_KEY=secret-value-2\n' ;;
  fail) echo "auth error" >&2; exit 1 ;;
esac
EOF
  chmod +x "$fakebin/infisical"
  printf '%s\n' "$fakebin"
}

test_wrapper_names_only_array_shape() {
  local fakebin out rc
  fakebin=$(make_wrapper_fakebin "$TMP_ROOT/wrapper-array")
  out=$(PATH="$fakebin:$PATH" "$WRAPPER" --projectId p1 --env dev 2>/dev/null); rc=$?
  expect_code 0 "$rc" "wrapper must succeed on the array export shape"
  [ "$out" = 'DB_URL
API_KEY' ] || fail "wrapper array output must be names only, got: $out"
  case "$out" in *secret-value*) fail "wrapper array output leaked a value" ;; esac
  pass "fm-secrets-names.sh: array shape yields names only"
}

test_wrapper_names_only_object_shape() {
  local fakebin out rc
  fakebin=$(make_wrapper_fakebin "$TMP_ROOT/wrapper-object")
  out=$(FAKE_SHAPE=object PATH="$fakebin:$PATH" "$WRAPPER" --projectId p1 --env dev 2>/dev/null); rc=$?
  expect_code 0 "$rc" "wrapper must succeed on the flat object export shape"
  [ "$out" = 'DB_URL
API_KEY' ] || fail "wrapper object output must be names only, got: $out"
  case "$out" in *secret-value*) fail "wrapper object output leaked a value" ;; esac
  pass "fm-secrets-names.sh: flat object shape yields names only"
}

test_wrapper_allows_empty_known_shapes() {
  local fakebin out rc shape
  for shape in empty-array empty-object; do
    fakebin=$(make_wrapper_fakebin "$TMP_ROOT/wrapper-$shape")
    out=$(FAKE_SHAPE=$shape PATH="$fakebin:$PATH" "$WRAPPER" --projectId p1 --env dev 2>/dev/null); rc=$?
    expect_code 0 "$rc" "wrapper must accept the empty $shape export shape"
    [ -z "$out" ] || fail "wrapper empty $shape output must be empty, got: $out"
  done
  pass "fm-secrets-names.sh: empty known shapes succeed without output"
}

test_wrapper_fails_closed_on_unknown_shape() {
  local fakebin out rc shape
  for shape in mixed nested array-value object-value number-value null-value garbage; do
    fakebin=$(make_wrapper_fakebin "$TMP_ROOT/wrapper-$shape")
    out=$(FAKE_SHAPE=$shape PATH="$fakebin:$PATH" "$WRAPPER" --projectId p1 --env dev 2>/dev/null); rc=$?
    [ "$rc" -ne 0 ] || fail "wrapper must exit non-zero on the $shape shape"
    [ -z "$out" ] || fail "wrapper must print NOTHING on the $shape shape, got: $out"
  done
  pass "fm-secrets-names.sh: unrecognized shapes print nothing and exit non-zero (no raw fallback)"
}

test_wrapper_fails_closed_on_cli_failure() {
  local fakebin out rc
  fakebin=$(make_wrapper_fakebin "$TMP_ROOT/wrapper-fail")
  out=$(FAKE_SHAPE=fail PATH="$fakebin:$PATH" "$WRAPPER" --projectId p1 --env dev 2>/dev/null); rc=$?
  [ "$rc" -ne 0 ] || fail "wrapper must exit non-zero when infisical fails"
  [ -z "$out" ] || fail "wrapper must print nothing on stdout when infisical fails, got: $out"
  pass "fm-secrets-names.sh: CLI failure prints nothing and exits non-zero"
}

test_wrapper_requires_project_and_env() {
  local out rc
  out=$("$WRAPPER" --projectId p1 2>&1); rc=$?
  expect_code 2 "$rc" "wrapper must refuse a missing --env"
  assert_contains "$out" '--env is required' "wrapper must name the missing flag"
  out=$("$WRAPPER" --env dev 2>&1); rc=$?
  expect_code 2 "$rc" "wrapper must refuse a missing --projectId"
  out=$("$WRAPPER" --projectId p1 --env dev --plain 2>&1); rc=$?
  expect_code 2 "$rc" "wrapper must refuse unknown arguments"
  assert_contains "$out" 'unknown argument' "wrapper must reject value-ish flags it does not own"
  pass "fm-secrets-names.sh: requires --projectId and --env, rejects unknown flags"
}

# --- task-worker installation by fm-spawn -----------------------------------

make_spawn_case() {  # <name> <harness> <id>
  local name=$1 harness=$2 id=$3 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_spawn_fakebin "$case_dir/fake" pi omp opencode claude codex)
  fm_test_spawn_home "$home" "$harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$home" "$id"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

read_case_record() {
  # shellcheck disable=SC2034 # CASE_DIR and PROJ_DIR are part of the shared record shape
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$1
EOF
}

run_spawn() {  # <home> <wt> <fakebin> <spawn-args...>
  # A ship spawn requires an explicit delivery contract; the values are
  # irrelevant to the vault guard, which arms for every task worker.
  local home=$1 wt=$2 fakebin=$3
  shift 3
  GROK_HOME="$home/grok-home" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$@" --mode no-mistakes --yolo off
}

fake_opencode_version() {  # <fakebin> <version>
  cat > "$1/opencode" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then printf '%s\\n' '$2'; fi
exit 0
SH
  chmod +x "$1/opencode"
}

# drive_ts_tool_call <ext> <command>: load a generated Pi or omp extension in a
# plain Node host and fire its tool_call handlers for one bash command. Prints
# the JSON of the first blocking result, or {} when nothing blocked, and
# "no-handler" when the extension registered no tool_call handler at all.
drive_ts_tool_call() {
  EXT_PATH="$1" COMMAND="$2" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
const mod = await import(pathToFileURL(process.env.EXT_PATH).href);
const handlers = [];
mod.default({
  on: (name, fn) => { if (name === "tool_call") handlers.push(fn); },
  events: { on() {} },
  getAllTools: () => [],
});
if (handlers.length === 0) {
  console.log("no-handler");
} else {
  let verdict = {};
  for (const handler of handlers) {
    const result = await handler({ type: "tool_call", toolName: "bash", input: { command: process.env.COMMAND } }, {});
    if (result && result.block) { verdict = result; break; }
  }
  console.log(JSON.stringify(verdict));
}
JS
}

assert_ts_extension_guards() {  # <label> <ext>
  local label=$1 ext=$2 out
  out=$(drive_ts_tool_call "$ext" 'infisical secrets') || fail "$label tool_call drive failed: $out"
  printf '%s' "$out" | jq -e '.block == true and (.reason | contains("[vault-secret-print]"))' >/dev/null 2>&1 \
    || fail "$label extension must block a secret listing with the reason code, got: $out"
  out=$(drive_ts_tool_call "$ext" 'infisical run -- npm start') || fail "$label allow drive failed: $out"
  [ "$out" = '{}' ] || fail "$label extension must allow the injection form, got: $out"
}

test_spawn_claude_worker_hook_denies_and_allows() {
  local rec id=vault-claude out settings cmd rc
  rec=$(make_spawn_case vault-claude claude "$id")
  read_case_record "$rec"
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR")
  expect_code 0 $? "claude spawn should succeed: $out"
  settings="$WT_DIR/.claude/settings.local.json"
  assert_present "$settings" "claude spawn did not write the worktree hook settings"
  [ "$(jq -r '.hooks.PreToolUse[0].matcher' "$settings")" = Bash ] \
    || fail "the claude worker vault hook must match the Bash tool: $(cat "$settings")"
  cmd=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$settings")
  out=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"infisical export --env=prod"}}' | sh -c "$cmd" 2>/dev/null); rc=$?
  expect_code 2 "$rc" "the claude worker hook must deny a secret export"
  [ -z "$out" ] || fail "the claude worker hook must keep stdout empty on deny: $out"
  out=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"infisical export --env=prod"}}' | sh -c "$cmd" 2>&1 >/dev/null)
  assert_contains "$out" '[vault-secret-print]' "the claude worker deny must carry the reason code"
  out=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"infisical run -- npm start"}}' | sh -c "$cmd" 2>&1); rc=$?
  expect_code 0 "$rc" "the claude worker hook must allow the injection form"
  [ -z "$out" ] || fail "the claude worker hook allow must be silent: $out"
  jq -e '.hooks.UserPromptSubmit and .hooks.Stop and .hooks.StopFailure and .hooks.SessionEnd' "$settings" >/dev/null \
    || fail "the vault hook must not displace the claude busy-state hooks: $(cat "$settings")"
  pass "fm-spawn: a claude task worker's PreToolUse hook denies value-printing infisical and allows injection"
}

assert_opencode_plugin_guards() {  # <label> <plugin> <shape>
  local label=$1 plugin=$2 shape=$3 out
  out=$(PLUGIN_PATH="$plugin" SHAPE="$shape" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
const mod = await import(pathToFileURL(process.env.PLUGIN_PATH).href);
let before;
if (process.env.SHAPE === "v2") {
  let hook = null;
  mod.default.setup({
    event: { subscribe: async () => [] },
    tool: { hook: (name, fn) => { if (name === "execute.before") hook = fn; } },
  });
  if (!hook) throw new Error("OpenCode 2 setup registered no execute.before hook");
  before = (command) => hook({ tool: "shell", input: { command } });
} else {
  const hooks = await mod.FmBusyState({});
  if (typeof hooks["tool.execute.before"] !== "function") throw new Error("OpenCode 1 plugin returned no tool.execute.before hook");
  before = (command) => hooks["tool.execute.before"]({ tool: "bash" }, { args: { command } });
}
let denied = "";
try { await before("infisical secrets get DB_URL --plain"); } catch (error) { denied = String(error.message); }
if (!denied.includes("[vault-secret-print]")) throw new Error(`secret print was not denied with its reason code: '${denied}'`);
await before("infisical run -- npm start");
await before("git status");
JS
  ) || fail "$label plugin vault drive failed: $out"
  [ -z "$out" ] || fail "$label plugin vault drive printed output: $out"
}

test_spawn_opencode_worker_plugins_deny_and_allow() {
  local rec id out plugin version shape
  for version in 1.18.32 2.0.21; do
    case "$version" in 1.*) shape=v1 ;; *) shape=v2 ;; esac
    id="vault-oc-$shape"
    rec=$(make_spawn_case "vault-opencode-$shape" opencode "$id")
    read_case_record "$rec"
    fake_opencode_version "$FAKEBIN_DIR" "$version"
    out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR")
    expect_code 0 $? "opencode $version spawn should succeed: $out"
    plugin="$WT_DIR/.opencode/plugins/fm-busy-state.js"
    assert_present "$plugin" "opencode $version spawn did not write the worker plugin"
    assert_opencode_plugin_guards "opencode $version" "$plugin" "$shape"
  done
  pass "fm-spawn: OpenCode 1 and 2 task-worker plugins deny value-printing infisical and allow injection"
}

test_spawn_pi_and_omp_worker_extensions_deny_and_allow() {
  local rec id harness out ext
  for harness in pi omp; do
    id="vault-$harness"
    rec=$(make_spawn_case "vault-$harness" "$harness" "$id")
    read_case_record "$rec"
    out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR")
    expect_code 0 $? "$harness spawn should succeed: $out"
    ext="$HOME_DIR/state/$id.$harness-ext.ts"
    assert_present "$ext" "$harness spawn did not write the worker extension"
    assert_ts_extension_guards "$harness" "$ext"
  done
  pass "fm-spawn: Pi and omp task-worker extensions block value-printing infisical and allow injection"
}

test_spawn_grok_worker_hook_is_pointer_gated() {
  local rec id=vault-grok out hook config cmd rc outside
  rec=$(make_spawn_case vault-grok grok "$id")
  read_case_record "$rec"
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR")
  expect_code 0 $? "grok spawn should succeed: $out"
  hook="$HOME_DIR/grok-home/hooks/fm-vault-guard.sh"
  config="$HOME_DIR/grok-home/hooks/fm-vault-guard.json"
  assert_present "$hook" "grok spawn did not write the global vault hook script"
  assert_present "$config" "grok spawn did not write the global vault hook registration"
  cmd=$(jq -r --arg tool Bash '.hooks.PreToolUse[]
    | select((.matcher // "") as $m | $m == "" or ($tool | test("^(?:" + $m + ")$")))
    | .hooks[] | select(.type == "command") | .command' "$config")
  [ -n "$cmd" ] && [ "$(printf '%s\n' "$cmd" | wc -l | tr -d ' ')" -eq 1 ] \
    || fail "the global grok vault hook must be the one PreToolUse command matched for the Bash tool: $cmd"
  outside="$CASE_DIR/not-a-task"
  mkdir -p "$outside"
  out=$(printf '%s' '{"hookEventName":"PreToolUse","toolName":"run_terminal_command","toolInput":{"command":"infisical secrets"}}' | GROK_WORKSPACE_ROOT="$outside" sh -c "$cmd" 2>&1); rc=$?
  expect_code 0 "$rc" "the global grok vault hook must be inert outside a task workspace"
  [ -z "$out" ] || fail "the global grok vault hook printed output outside a task workspace: $out"
  out=$(printf '%s' '{"hookEventName":"PreToolUse","toolName":"run_terminal_command","toolInput":{"command":"infisical secrets"}}' | GROK_WORKSPACE_ROOT="$WT_DIR" sh -c "$cmd" 2>/dev/null); rc=$?
  expect_code 2 "$rc" "the global grok vault hook must deny inside the task workspace"
  printf '%s' "$out" | jq -e '.decision == "deny" and (.reason | contains("[vault-secret-print]"))' >/dev/null 2>&1 \
    || fail "the grok deny must carry its stdout decision object: $out"
  out=$(printf '%s' '{"hookEventName":"PreToolUse","toolName":"run_terminal_command","toolInput":{"command":"infisical run -- npm start"}}' | GROK_WORKSPACE_ROOT="$WT_DIR" sh -c "$cmd" 2>&1); rc=$?
  expect_code 0 "$rc" "the global grok vault hook must allow the injection form"
  [ -z "$out" ] || fail "the global grok vault hook allow must be silent: $out"
  pass "fm-spawn: the grok task-worker vault hook denies in its task workspace and is inert elsewhere"
}

# Codex task workers launch with the hook layer disabled so an untrusted
# project hook can never park them on a trust modal; the vault guard does not
# reopen that layer (docs/vault-guard.md records Codex workers as uncovered).
test_spawn_codex_worker_writes_no_hook_file() {
  local rec id=vault-codex out
  rec=$(make_spawn_case vault-codex codex "$id")
  read_case_record "$rec"
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR")
  expect_code 0 $? "codex spawn should succeed: $out"
  assert_absent "$WT_DIR/.codex/hooks.json" "a codex task worker must not get a worktree hook file"
  pass "fm-spawn: a codex task worker gets no worktree hook file"
}

# A secondmate home is a firstmate checkout whose tracked primary hooks carry
# the guard, so the spawn-generated wiring must not add a second copy.
seed_secondmate_home() { # <home> <id>
  local home=$1 id=$2
  mkdir -p "$home/bin" "$home/data" "$home/state" "$home/config" "$home/projects"
  cp "$ROOT/bin/fm-turnend-guard.sh" "$home/bin/fm-turnend-guard.sh"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf 'charter\n' > "$home/data/charter.md"
  fm_git_init_commit "$home"
}

test_spawn_secondmate_wiring_adds_no_vault_copy() {
  local case_dir primary sm fakebin harness id out
  for harness in claude pi; do
    id="vault-sm-$harness"
    case_dir="$TMP_ROOT/vault-sm-$harness"
    primary="$case_dir/primary"
    sm="$case_dir/sm"
    mkdir -p "$case_dir"
    fakebin=$(make_spawn_fakebin "$case_dir/fake" "$harness")
    fm_test_spawn_home "$primary" "$harness"
    seed_secondmate_home "$sm" "$id"
    out=$(FM_BACKEND=tmux fm_test_run_spawn "$primary" "$sm" "$fakebin" "$id" "$sm" "$harness" --secondmate) \
      || fail "$harness secondmate spawn failed: $out"
    case "$harness" in
      claude)
        jq -e '.hooks.UserPromptSubmit and (.hooks.PreToolUse | not)' "$primary/state/$id.claude-settings.json" >/dev/null \
          || fail "a claude secondmate's generated settings must carry no vault hook: $(cat "$primary/state/$id.claude-settings.json")"
        ;;
      pi)
        out=$(drive_ts_tool_call "$primary/state/$id.pi-ext.ts" 'infisical secrets') || fail "pi secondmate drive failed: $out"
        [ "$out" = no-handler ] || fail "a pi secondmate's generated extension must register no vault handler, got: $out"
        ;;
    esac
  done
  pass "fm-spawn: secondmate wiring adds no vault copy beside the home's tracked primary hooks"
}

test_full_acceptance_matrix
test_cursor_duplicate_allows_without_reclassifying
test_fail_open_empty_stdin
test_fail_open_unparseable_json
test_fail_open_missing_node
test_fail_open_missing_jq_on_stdin
test_prefilter_skips_node_without_infisical_substring
test_prefilter_delegates_quote_split_token
test_policy_cli_direct
test_wrapper_names_only_array_shape
test_wrapper_names_only_object_shape
test_wrapper_allows_empty_known_shapes
test_wrapper_fails_closed_on_unknown_shape
test_wrapper_fails_closed_on_cli_failure
test_wrapper_requires_project_and_env
test_spawn_claude_worker_hook_denies_and_allows
test_spawn_opencode_worker_plugins_deny_and_allow
test_spawn_pi_and_omp_worker_extensions_deny_and_allow
test_spawn_grok_worker_hook_is_pointer_gated
test_spawn_codex_worker_writes_no_hook_file
test_spawn_secondmate_wiring_adds_no_vault_copy
