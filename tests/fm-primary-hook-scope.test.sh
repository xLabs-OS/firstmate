#!/usr/bin/env bash
# Behavior regression for the task-worker boundary shared by every tracked
# primary hook family. A firstmate-repo task worktree inherits these tracked
# registrations, so FM_TASK_ID must make each one inert while an unmarked
# primary session keeps the same registration active.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-primary-hook-scope)
export NODE_NO_WARNINGS=1

test_shared_primary_scope_excludes_task_workers() {
  local repo state status
  repo="$TMP_ROOT/shared-primary"
  state="$repo/state"
  fm_git_init_commit "$repo"
  mkdir -p "$repo/bin" "$state"
  printf '# Firstmate scope fixture\n' > "$repo/AGENTS.md"

  FM_TASK_ID=task-probe bash -c '. "$1"; fm_primary_scope_matches "$2" "$3"' \
    _ "$ROOT/bin/fm-primary-scope-lib.sh" "$repo" "$state" >/dev/null 2>&1
  status=$?
  [ "$status" -eq 1 ] || fail "task-worker primary-scope probe exited $status, not 1"

  # shellcheck disable=SC2016 # single quotes intentional: $1/$2/$3 expand inside the bash -c script, not here
  env -u FM_TASK_ID bash -c '. "$1"; fm_primary_scope_matches "$2" "$3"' \
    _ "$ROOT/bin/fm-primary-scope-lib.sh" "$repo" "$state" >/dev/null 2>&1
  status=$?
  [ "$status" -eq 0 ] || fail "unmarked primary-scope probe exited $status, not 0"
  pass "shared primary scope is inert for task workers and active for the primary session"
}

install_command_hook_fixture() { # <root> <registration>
  local root=$1 registration=$2 script
  mkdir -p "$root/bin" "$root/$(dirname "$registration")"
  printf '# Firstmate hook fixture\n' > "$root/AGENTS.md"
  cp "$ROOT/$registration" "$root/$registration"
  for script in fm-sessionstart-run.sh fm-arm-pretool-check.sh fm-cd-pretool-check.sh \
    fm-vault-pretool-check.sh fm-subagent-pretool-check.sh fm-turnend-guard.sh fm-claude-stop-autoarm.sh \
    fm-sessionstart-cursor.sh fm-turnend-guard-cursor.sh fm-sessionstart-nudge.sh \
    fm-turnend-guard-grok.sh fm-host-mirror.sh fm-stow-guard.sh fm-codex-stop-park.sh; do
    cat > "$root/bin/$script" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$(basename "$0")" >> "${FM_HOOK_CALLS:?}"
cat >/dev/null 2>&1 || true
exit 0
SH
    chmod +x "$root/bin/$script"
  done
}

# Dispatches <event> the way the harness does: only entries whose matcher is
# absent or fully matches <tool> run.
run_registered_commands() { # <root> <registration> <calls> <event> <tool> [task-id]
  local root=$1 registration=$2 calls=$3 event=$4 tool=$5 task_id=${6-} command
  while IFS= read -r command; do
    [ -n "$command" ] || continue
    printf '{"source":"startup"}' | (
      cd "$root" || exit 1
      # shellcheck disable=SC2030 # The export is deliberately scoped to this one hook subshell.
      if [ -n "$task_id" ]; then export FM_TASK_ID="$task_id"; else unset FM_TASK_ID; fi
      env -u GROK_AGENT -u GROK_HOOK_EVENT -u GROK_HOOK_NAME \
        FM_HOOK_CALLS="$calls" CLAUDE_PROJECT_DIR="$root" \
        CURSOR_PROJECT_DIR="$root" GROK_WORKSPACE_ROOT="$root" bash -c "$command"
    )
  done < <(jq -r --arg event "$event" --arg tool "$tool" '.hooks[$event][]?
    | select((.matcher // "") as $m | $m == "" or ($tool | test("^(?:" + $m + ")$")))
    | (.hooks // [.])[] | select(.type? == "command") | .command' "$root/$registration")
}

# <spec> lines are "<event>|<tool>|<checker,...>": the primary hook inventory
# each harness must dispatch for that event (docs/turnend-guard.md,
# docs/sessionstart-nudge.md, docs/arm-pretool-check.md, docs/cd-guard.md,
# docs/vault-guard.md, docs/subagent-guard.md), listed with repeats in sorted
# order. Codex routes its session-start and stop hooks through
# bin/fm-codex-stop-park.sh (docs/supervision-protocols/codex.md).
assert_command_registration_scope() { # <label> <registration> <spec>
  local label=$1 registration=$2 spec=$3 root calls event tool expected actual
  root="$TMP_ROOT/commands/$label"
  calls="$root/calls"
  install_command_hook_fixture "$root" "$registration"
  while IFS='|' read -r event tool expected; do
    [ -n "$event" ] || continue
    rm -f "$calls"
    run_registered_commands "$root" "$registration" "$calls" "$event" "$tool"
    actual=$( { [ -e "$calls" ] && sort "$calls"; } | paste -sd, -)
    [ "$actual" = "$expected" ] \
      || fail "$label $event${tool:+ ($tool)} dispatched [$actual], expected [$expected]"

    rm -f "$calls"
    run_registered_commands "$root" "$registration" "$calls" "$event" "$tool" task-probe
    [ ! -e "$calls" ] || fail "$label $event invoked a primary hook under FM_TASK_ID: $(cat "$calls")"
  done <<EOF
$spec
EOF
  pass "$label command hooks are active in primary sessions and inert in task workers"
}

test_command_hook_families_respect_task_scope() {
  assert_command_registration_scope claude .claude/settings.json "SessionStart||fm-sessionstart-run.sh
PreToolUse|Bash|fm-arm-pretool-check.sh,fm-cd-pretool-check.sh,fm-subagent-pretool-check.sh,fm-vault-pretool-check.sh
PreToolUse|Agent|fm-subagent-pretool-check.sh
UserPromptSubmit||fm-host-mirror.sh
Stop||fm-claude-stop-autoarm.sh,fm-host-mirror.sh,fm-stow-guard.sh,fm-turnend-guard.sh
StopFailure||fm-claude-stop-autoarm.sh"
  assert_command_registration_scope codex .codex/hooks.json "SessionStart||fm-codex-stop-park.sh
PreToolUse|Bash|fm-arm-pretool-check.sh,fm-cd-pretool-check.sh,fm-vault-pretool-check.sh
Stop||fm-codex-stop-park.sh,fm-codex-stop-park.sh"
  assert_command_registration_scope cursor .cursor/hooks.json "sessionStart||fm-sessionstart-cursor.sh
preToolUse|Shell|fm-arm-pretool-check.sh,fm-cd-pretool-check.sh,fm-vault-pretool-check.sh
preToolUse|Read|
stop||fm-turnend-guard-cursor.sh
beforeSubmitPrompt||fm-host-mirror.sh
afterAgentResponse||fm-host-mirror.sh"
  assert_command_registration_scope grok-cd .grok/hooks/fm-primary-cd-check.json "PreToolUse|Bash|fm-cd-pretool-check.sh"
  assert_command_registration_scope grok-vault .grok/hooks/fm-primary-vault-check.json "PreToolUse|Bash|fm-vault-pretool-check.sh"
  assert_command_registration_scope grok-pretool .grok/hooks/fm-primary-pretool-check.json "PreToolUse|Bash|fm-arm-pretool-check.sh"
  assert_command_registration_scope grok-sessionstart .grok/hooks/fm-primary-sessionstart-nudge.json "SessionStart||fm-sessionstart-nudge.sh"
  assert_command_registration_scope grok-turnend .grok/hooks/fm-primary-turnend-guard.json "Stop||fm-turnend-guard-grok.sh"
}

test_cursor_hook_output_excludes_login_profile() {
  local root="$TMP_ROOT/cursor-profile" home="$TMP_ROOT/cursor-profile-home" registration=.cursor/hooks.json out
  install_command_hook_fixture "$root" "$registration"
  mkdir -p "$home"
  printf 'echo login-banner\n' > "$home/.bash_profile"
  out=$(for event in sessionStart stop beforeSubmitPrompt afterAgentResponse; do
    HOME="$home" run_registered_commands "$root" "$registration" "$root/calls" "$event" ""
  done
  HOME="$home" run_registered_commands "$root" "$registration" "$root/calls" preToolUse Shell)
  [ -s "$root/calls" ] || fail "Cursor profile probe invoked no hook commands"
  [ -z "$out" ] || fail "login profile output leaked into Cursor hook stdout: $out"
  pass "Cursor hook stdout excludes login profile output"
}

# The vault contract (docs/vault-guard.md) is the oracle here: a secret listing
# such as `infisical secrets` is denied, a non-printing `infisical --version` is
# allowed. The real checker and policy owners run behind each tracked primary
# registration, so a registration that loses its vault entry stops blocking.
VAULT_SECRET_LISTING='infisical secrets'
VAULT_WINDOWS_LISTING='infisical.exe secrets'
VAULT_NON_PRINTING='infisical --version'

install_vault_owners() { # <root>
  mkdir -p "$1/bin"
  cp "$ROOT/bin/fm-vault-pretool-check.sh" "$ROOT/bin/fm-vault-command-policy.mjs" \
    "$ROOT/bin/fm-arm-command-policy.mjs" "$ROOT/bin/fm-hook-host-lib.sh" "$1/bin/"
}

# The deny signal each harness consumes (docs/arm-pretool-check.md and
# docs/cd-guard.md harness wiring): Claude blocks on exit 2 with stdout empty,
# Codex on exit 2, Cursor reads a returned permission=deny object with exit 0,
# and Grok reads a stdout decision=deny object.
harness_denied() { # <signal> <exit-status> <stdout>
  case "$1" in
    claude) [ "$2" -eq 2 ] && [ -z "$3" ] ;;
    codex) [ "$2" -eq 2 ] ;;
    cursor) [ "$2" -eq 0 ] && printf '%s' "$3" | jq -e '.permission == "deny"' >/dev/null 2>&1 ;;
    grok) printf '%s' "$3" | jq -e '.decision == "deny"' >/dev/null 2>&1 ;;
    *) fail "unknown harness deny signal: $1" ;;
  esac
}

# Runs only the commands the harness dispatches for <event> and <tool>: entries
# whose matcher is absent or fully matches the tool name.
registration_denies() { # <root> <registration> <event> <tool> <signal> <payload> [task-id]
  local root=$1 registration=$2 event=$3 tool=$4 signal=$5 payload=$6 task_id=${7-} command out rc
  while IFS= read -r command; do
    [ -n "$command" ] || continue
    out=$(printf '%s' "$payload" | (
      cd "$root" || exit 1
      # shellcheck disable=SC2031 # The export is deliberately scoped to this one hook subshell.
      if [ -n "$task_id" ]; then export FM_TASK_ID="$task_id"; else unset FM_TASK_ID; fi
      env -u GROK_AGENT -u GROK_HOOK_EVENT -u GROK_HOOK_NAME FM_HOOK_CALLS="$root/calls" \
        CLAUDE_PROJECT_DIR="$root" CURSOR_PROJECT_DIR="$root" GROK_WORKSPACE_ROOT="$root" \
        bash -c "$command" 2>/dev/null
    ))
    rc=$?
    harness_denied "$signal" "$rc" "$out" && return 0
  done < <(jq -r --arg event "$event" --arg tool "$tool" '.hooks[$event][]?
    | select((.matcher // "") as $m | $m == "" or ($tool | test("^(?:" + $m + ")$")))
    | (.hooks // [.])[] | select(.type? == "command") | .command' "$root/$registration")
  return 1
}

assert_vault_registration() { # <label> <registration> <event> <tool> <signal> <payload-format>
  local label=$1 registration=$2 event=$3 tool=$4 signal=$5 format=$6 root listing
  root="$TMP_ROOT/vault/$label"
  install_command_hook_fixture "$root" "$registration"
  install_vault_owners "$root"
  for listing in "$VAULT_SECRET_LISTING" "$VAULT_WINDOWS_LISTING"; do
    # shellcheck disable=SC2059 # the payload format is the per-harness JSON shape
    registration_denies "$root" "$registration" "$event" "$tool" "$signal" "$(printf "$format" "$listing")" \
      || fail "$label primary registration did not block the secret listing: $listing"
    # shellcheck disable=SC2059
    if registration_denies "$root" "$registration" "$event" "$tool" "$signal" "$(printf "$format" "$listing")" task-probe; then
      fail "$label primary registration blocked under FM_TASK_ID instead of standing down: $listing"
    fi
  done
  # shellcheck disable=SC2059
  if registration_denies "$root" "$registration" "$event" "$tool" "$signal" "$(printf "$format" "$VAULT_NON_PRINTING")"; then
    fail "$label primary registration blocked a non-printing infisical command"
  fi
  pass "$label primary registration blocks a secret listing and stands down in task workers"
}

test_vault_registrations_enforce_contract() {
  local label registration event tool signal format
  while IFS='|' read -r label registration event tool signal format; do
    assert_vault_registration "$label" "$registration" "$event" "$tool" "$signal" "$format"
  done <<'EOF'
claude|.claude/settings.json|PreToolUse|Bash|claude|{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"%s"}}
codex|.codex/hooks.json|PreToolUse|Bash|codex|{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"%s"}}
cursor|.cursor/hooks.json|preToolUse|Shell|cursor|{"hook_event_name":"preToolUse","tool_name":"Shell","cursor_version":"1.0.0","tool_input":{"command":"%s"}}
grok|.grok/hooks/fm-primary-vault-check.json|PreToolUse|Bash|grok|{"hookEventName":"PreToolUse","toolName":"run_terminal_command","toolInput":{"command":"%s"}}
EOF
}

test_opencode_vault_plugin_enforces_contract() {
  local root="$TMP_ROOT/vault/opencode" mode out status
  mkdir -p "$root/.opencode/plugins"
  cp -R "$ROOT/.opencode/plugins/." "$root/.opencode/plugins/"
  install_vault_owners "$root"
  for mode in primary worker; do
    if [ "$mode" = worker ]; then
      out=$(FM_TASK_ID=task-probe MODE="$mode" ROOT_DIR="$root" SECRET="$VAULT_SECRET_LISTING" \
        WINDOWS_SECRET="$VAULT_WINDOWS_LISTING" BENIGN="$VAULT_NON_PRINTING" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";

const plugin = `${process.env.ROOT_DIR}/.opencode/plugins/fm-primary-vault-check.js`;
const mod = await import(`${pathToFileURL(plugin).href}?vault=${Date.now()}`);
const hooks = await mod.FmPrimaryVaultCheck({ directory: process.env.ROOT_DIR, worktree: process.env.ROOT_DIR });
const before = hooks?.["tool.execute.before"];
if (before) {
  await before({ tool: "bash" }, { args: { command: process.env.SECRET } });
}
JS
      )
    else
      out=$(env -u FM_TASK_ID MODE="$mode" ROOT_DIR="$root" SECRET="$VAULT_SECRET_LISTING" \
        WINDOWS_SECRET="$VAULT_WINDOWS_LISTING" BENIGN="$VAULT_NON_PRINTING" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";

const plugin = `${process.env.ROOT_DIR}/.opencode/plugins/fm-primary-vault-check.js`;
const mod = await import(`${pathToFileURL(plugin).href}?vault=${Date.now()}`);
const hooks = await mod.FmPrimaryVaultCheck({ directory: process.env.ROOT_DIR, worktree: process.env.ROOT_DIR });
const before = hooks["tool.execute.before"];
await before({ tool: "bash" }, { args: { command: process.env.BENIGN } });
for (const command of [process.env.SECRET, process.env.WINDOWS_SECRET]) {
  let denied = false;
  try {
    await before({ tool: "bash" }, { args: { command } });
  } catch (error) {
    denied = String(error?.message ?? "").includes("[vault-secret-print]");
  }
  if (!denied) throw new Error(`the primary OpenCode vault plugin did not block: ${command}`);
}
JS
      )
    fi
    status=$?
    expect_code 0 "$status" "OpenCode vault plugin $mode: $out"
    [ -z "$out" ] || fail "OpenCode vault plugin $mode test printed output: $out"
  done
  pass "OpenCode primary vault plugin blocks a secret listing and stands down in task workers"
}

test_opencode_plugin_scope() {
  local plugin export_name mode out status
  while IFS='|' read -r plugin export_name; do
    for mode in primary worker; do
      if [ "$mode" = worker ]; then
        out=$(FM_TASK_ID=task-probe MODE="$mode" PLUGIN="$ROOT/.opencode/plugins/$plugin" \
          EXPORT_NAME="$export_name" WORKTREE="$ROOT" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";

const mod = await import(`${pathToFileURL(process.env.PLUGIN).href}?scope=${Date.now()}`);
const client = { session: { promptAsync: async () => {} } };
const hooks = await mod[process.env.EXPORT_NAME]({
  client,
  directory: process.env.WORKTREE,
  worktree: process.env.WORKTREE,
});
if (process.env.MODE === "primary" && (!hooks || Object.keys(hooks).length === 0)) {
  throw new Error("unmarked primary plugin registered no hooks");
}
if (process.env.MODE === "worker" && (!hooks || Object.keys(hooks).length !== 0)) {
  throw new Error(`task worker plugin returned hooks: ${Object.keys(hooks ?? {}).join(",")}`);
}
let registrations = 0;
mod.default.setup({
  location: { project: { directory: process.env.WORKTREE } },
  event: { subscribe: async () => { registrations += 1; return []; } },
  tool: { hook: () => { registrations += 1; } },
});
if (registrations !== 0) {
  throw new Error(`task worker plugin setup made ${registrations} registrations`);
}
JS
        )
      else
        out=$(env -u FM_TASK_ID MODE="$mode" PLUGIN="$ROOT/.opencode/plugins/$plugin" \
          EXPORT_NAME="$export_name" WORKTREE="$ROOT" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";

const mod = await import(`${pathToFileURL(process.env.PLUGIN).href}?scope=${Date.now()}`);
const client = { session: { promptAsync: async () => {} } };
const hooks = await mod[process.env.EXPORT_NAME]({
  client,
  directory: process.env.WORKTREE,
  worktree: process.env.WORKTREE,
});
if (!hooks || Object.keys(hooks).length === 0) {
  throw new Error("unmarked primary plugin registered no hooks");
}
let registrations = 0;
mod.default.setup({
  location: { project: { directory: process.env.WORKTREE } },
  event: { subscribe: async () => { registrations += 1; return []; } },
  tool: { hook: () => { registrations += 1; } },
});
if (registrations === 0) {
  throw new Error("unmarked primary plugin setup registered no handlers");
}
JS
        )
      fi
      status=$?
      expect_code 0 "$status" "OpenCode $plugin $mode scope: $out"
      [ -z "$out" ] || fail "OpenCode $plugin $mode-scope test printed output: $out"
    done
  done <<'EOF'
fm-primary-cd-check.js|FmPrimaryCdCheck
fm-primary-pretool-check.js|FmPrimaryPretoolCheck
fm-primary-sessionstart-nudge.js|FmPrimarySessionstartNudge
fm-primary-turnend-guard.js|FmPrimaryTurnendGuard
fm-primary-vault-check.js|FmPrimaryVaultCheck
fm-primary-watch-arm.js|FmPrimaryWatchArm
EOF
  pass "OpenCode primary plugins are active in primary sessions and inert in task workers"
}

install_extension_fixture() { # <fixture>
  local fixture=$1
  mkdir -p "$fixture/.pi" "$fixture/.omp" \
    "$fixture/node_modules/@earendil-works/pi-ai" \
    "$fixture/node_modules/@earendil-works/pi-coding-agent" \
    "$fixture/node_modules/@earendil-works/pi-tui" \
    "$fixture/node_modules/typebox"
  cp -RL "$ROOT/.pi/extensions" "$fixture/.pi/extensions"
  cp -RL "$ROOT/.omp/extensions" "$fixture/.omp/extensions"
  printf '{"type":"module"}\n' > "$fixture/package.json"
  printf '{"name":"@earendil-works/pi-ai","type":"module","exports":"./index.js"}\n' \
    > "$fixture/node_modules/@earendil-works/pi-ai/package.json"
  cat > "$fixture/node_modules/@earendil-works/pi-ai/index.js" <<'JS'
export const clampThinkingLevel = (_model, level) => level;
export const getSupportedThinkingLevels = () => ["low"];
JS
  printf '{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}\n' \
    > "$fixture/node_modules/@earendil-works/pi-coding-agent/package.json"
  cat > "$fixture/node_modules/@earendil-works/pi-coding-agent/index.js" <<'JS'
class Component {
  addChild() {}
  clear() {}
  render() { return []; }
  setBgFn() {}
}
export class AssistantMessageComponent { updateContent() {} }
export class UserMessageComponent { render() { return []; } }
export class InteractiveMode {
  addMessageToChat() {}
  getAllQueuedMessages() { return { steering: [], followUp: [] }; }
  updatePendingMessagesDisplay() {}
  clearAllQueues() { return { steering: [], followUp: [] }; }
  restoreQueuedMessagesToEditor() { return 0; }
}
export class DefaultResourceLoader extends Component {}
export class DynamicBorder extends Component {}
export class ModelRuntime extends Component {}
export class SessionManager extends Component {}
export class ToolExecutionComponent extends Component {}
export const createAgentSession = async () => ({});
const tool = (name) => () => ({
  name,
  parameters: {},
  execute: async () => ({ content: [] }),
  renderCall: () => new Component(),
  renderResult: () => new Component(),
});
export const createBashToolDefinition = tool("bash");
export const createEditToolDefinition = tool("edit");
export const createFindToolDefinition = tool("find");
export const createGrepToolDefinition = tool("grep");
export const createLsToolDefinition = tool("ls");
export const createReadToolDefinition = tool("read");
export const createWriteToolDefinition = tool("write");
export const getAgentDir = () => process.cwd();
export const keyHint = () => "key";
export const getMarkdownTheme = () => ({});
export const VERSION = "0.99.0";
JS
  printf '{"name":"@earendil-works/pi-tui","type":"module","exports":"./index.js"}\n' \
    > "$fixture/node_modules/@earendil-works/pi-tui/package.json"
  cat > "$fixture/node_modules/@earendil-works/pi-tui/index.js" <<'JS'
class Component {
  addChild() {}
  clear() {}
  render() { return []; }
  setBgFn() {}
}
export class Box extends Component {}
export class Container extends Component {}
export class Input extends Component {}
export class SelectList extends Component {}
export class Text extends Component {}
export const fuzzyFilter = (items) => items;
export const getKeybindings = () => ({ matches: () => false });
JS
  printf '{"name":"typebox","type":"module","exports":"./index.js"}\n' \
    > "$fixture/node_modules/typebox/package.json"
  cat > "$fixture/node_modules/typebox/index.js" <<'JS'
export const Type = new Proxy({}, { get: () => (..._args) => ({}) });
JS
}

assert_extension_scope() { # <fixture> <extension>
  local fixture=$1 extension=$2 mode out status
  for mode in primary worker; do
    if [ "$mode" = worker ]; then
      out=$(FM_TASK_ID=task-probe MODE="$mode" EXT="$fixture/$extension" \
        FM_HOME="$fixture/home-worker" node --input-type=module 2>&1 <<'JS'
import { mkdirSync } from "node:fs";
import { pathToFileURL } from "node:url";

mkdirSync(`${process.env.FM_HOME}/state`, { recursive: true });
const mod = await import(`${pathToFileURL(process.env.EXT).href}?scope=${Date.now()}`);
const calls = [];
const pi = {
  events: {
    emit() {},
    on(name) { calls.push(`events:${name}`); },
  },
  getAllTools() { return []; },
  on(name) { calls.push(`on:${name}`); },
  registerCommand(name) { calls.push(`command:${name}`); },
  registerEntryRenderer(name) { calls.push(`renderer:${name}`); },
  registerTool(tool) { calls.push(`tool:${tool?.name ?? "unknown"}`); },
  sendMessage() {},
  sendUserMessage() {},
};

await mod.default(pi);
if (process.env.MODE === "worker" && calls.length !== 0) {
  throw new Error(`task worker extension registered: ${calls.join(",")}`);
}
JS
      )
    else
      out=$(env -u FM_TASK_ID MODE="$mode" EXT="$fixture/$extension" \
        FM_HOME="$fixture/home-primary" node --input-type=module 2>&1 <<'JS'
import { mkdirSync } from "node:fs";
import { pathToFileURL } from "node:url";

mkdirSync(`${process.env.FM_HOME}/state`, { recursive: true });
const mod = await import(`${pathToFileURL(process.env.EXT).href}?scope=${Date.now()}`);
const calls = [];
const pi = {
  events: {
    emit() {},
    on(name) { calls.push(`events:${name}`); },
  },
  getAllTools() { return []; },
  on(name) { calls.push(`on:${name}`); },
  registerCommand(name) { calls.push(`command:${name}`); },
  registerEntryRenderer(name) { calls.push(`renderer:${name}`); },
  registerTool(tool) { calls.push(`tool:${tool?.name ?? "unknown"}`); },
  sendMessage() {},
  sendUserMessage() {},
};

await mod.default(pi);
if (calls.length === 0) throw new Error("unmarked primary extension registered nothing");
JS
      )
    fi
    status=$?
    expect_code 0 "$status" "$extension $mode scope: $out"
    [ -z "$out" ] || fail "$extension $mode-scope test printed output: $out"
  done
}

assert_extension_vault_contract() { # <fixture> <extension>
  local fixture=$1 extension=$2 out status
  out=$(env -u FM_TASK_ID EXT="$fixture/$extension" FM_HOME="$fixture/home-primary" \
    SECRET="$VAULT_SECRET_LISTING" WINDOWS_SECRET="$VAULT_WINDOWS_LISTING" BENIGN="$VAULT_NON_PRINTING" node --input-type=module 2>&1 <<'JS'
import { mkdirSync } from "node:fs";
import { pathToFileURL } from "node:url";

mkdirSync(`${process.env.FM_HOME}/state`, { recursive: true });
const mod = await import(`${pathToFileURL(process.env.EXT).href}?vault=${Date.now()}`);
const handlers = new Map();
const pi = {
  events: { emit() {}, on() {} },
  getAllTools() { return []; },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerEntryRenderer() {},
  registerTool() {},
  sendMessage() {},
  sendUserMessage() {},
};
await mod.default(pi);
const toolCall = handlers.get("tool_call");
if (!toolCall) throw new Error("the primary extension registered no tool_call handler");
const run = (command) => toolCall({ type: "tool_call", toolName: "bash", input: { command } });
const benign = await run(process.env.BENIGN);
if (benign?.block) throw new Error(`a non-printing infisical command was blocked: ${benign.reason}`);
for (const command of [process.env.SECRET, process.env.WINDOWS_SECRET]) {
  const secret = await run(command);
  if (!secret?.block || !String(secret.reason).includes("[vault-secret-print]")) {
    throw new Error(`a secret listing was not blocked: ${command}: ${JSON.stringify(secret)}`);
  }
}
JS
  )
  status=$?
  expect_code 0 "$status" "$extension vault contract: $out"
  [ -z "$out" ] || fail "$extension vault contract test printed output: $out"
}

test_pi_and_omp_extension_scope() {
  local fixture extension
  fixture="$TMP_ROOT/extensions"
  install_extension_fixture "$fixture"
  for extension in \
    .pi/extensions/fm-branch-supervision.ts \
    .pi/extensions/fm-calm.ts \
    .pi/extensions/fm-primary-pi-watch.ts \
    .pi/extensions/fm-primary-turnend-guard.ts \
    .omp/extensions/fm-primary-omp-watch.ts \
    .omp/extensions/fm-primary-turnend-guard.ts; do
    assert_extension_scope "$fixture" "$extension"
  done
  install_vault_owners "$fixture"
  for extension in .pi/extensions/fm-primary-turnend-guard.ts .omp/extensions/fm-primary-turnend-guard.ts; do
    assert_extension_vault_contract "$fixture" "$extension"
  done
  pass "Pi and omp primary extensions are active in primary sessions and inert in task workers"
  pass "Pi and omp primary extensions block a secret listing through the vault guard"
}

test_shared_primary_scope_excludes_task_workers
test_command_hook_families_respect_task_scope
test_cursor_hook_output_excludes_login_profile
test_vault_registrations_enforce_contract
test_opencode_plugin_scope
test_opencode_vault_plugin_enforces_contract
test_pi_and_omp_extension_scope
