# Vault-guard PreToolUse seatbelt

This document is the authoritative human-readable contract for the vault-guard PreToolUse seatbelt.
`bin/fm-vault-command-policy.mjs` is the single owner of the block/allow decision; it reuses the shell classifier owned by `bin/fm-arm-command-policy.mjs`.
`bin/fm-vault-pretool-check.sh` is the stable harness transport and output renderer.
`bin/fm-secrets-names.sh` is the sanctioned names-only listing wrapper; its header owns its exact flag and parse contract.

## Purpose

An agent once listed Infisical secret VALUES into its session transcript with a raw listing command while its instructions said names-only, and the only remedy was secret rotation.
Instruction-following fails where enforcement does not exist, so this seatbelt denies value-printing infisical forms mechanically before they execute in every session it is installed into.

## Policy

The policy is fail-closed: only provably value-safe forms are allowed, and shell the classifier cannot prove safe denies whenever the infisical token is present.

| Command shape | Decision | Reason code |
| --- | --- | --- |
| `infisical run [flags] -- <cmd>` / `--command '<cmd>'` (injection form) | allow | |
| `infisical login`, `infisical init`, `infisical help` | allow | |
| `--help`, `-h`, or `--version` before any `--` terminator | allow | |
| `command -v infisical` / `command -V infisical` (existence query, the cd-guard's carve-out) | allow | |
| `bin/fm-secrets-names.sh ...` (names-only wrapper) | allow (by construction: it never matches the infisical token) | |
| Any other subcommand (`secrets`, `export`, `get`, ...), bare `infisical`, or a flags-only invocation | deny | `vault-secret-print` |
| A `run` child that dumps the injected env: `env`/`printenv`/`set`/`export`/`declare`/`typeset` (through resolved option-bearing wrappers and forwarders such as `nice -n 1`, `stdbuf -oL`, `watch -n 5`, and `xargs -I {}` too), an `echo`/`printf` carrying a `$`, or a shell/`eval` payload reaching one of those | deny | `vault-run-dump` |
| Executed infisical inside substitutions, subshells, literal `sh -c`/`eval` payloads, or heredocs fed to a stdin-mode shell | classified recursively, same rules as above | |
| Unclassifiable with the token present: lexer errors, unsupported compound grammar (`if`/`for`/`while`/`case`/`time`/...), dynamic (non-literal) payloads or command words, unresolved wrapper or forwarder options, or an indirect executor (`xargs`, `watch`, `nice`, ...) whose arguments carry the token | deny | `unclassifiable-vault-command` |

Token matching is case-insensitive end to end (prefilter and policy), because macOS's default case-insensitive filesystem executes `Infisical secrets` as the real binary.
The run-child dump check also resolves cobra's glued short form (`-cprintenv`, `-c=x`) and skips `builtin` prefixes, so `sh -c 'builtin export'` under `run` still denies.
Data mentions stay data: quoted arguments (`echo "infisical secrets"`), grep patterns, comments, and heredoc bodies fed to non-shell commands never make the outer command relevant.
Any `--command` string payload of `run` is itself classified as a program running with the injected environment, where ALL unclassifiable syntax denies (no token-gating - the environment it runs in is already the protected material).
The deny reasons name the two sanctioned paths so the denied agent can self-correct: `bin/fm-secrets-names.sh --projectId <id> --env <slug>` for names, `infisical run [flags] -- <cmd>` for injection.

Out of scope, by the same agent-mistake threat model as the arm and cd guards: opaque dynamic dataflow that never carries the token (`bash -c "$WHOLE_COMMAND"`), value dumping by an arbitrary workload binary the child runs (`node -e 'console.log(process.env)'`), and deliberate byte-level obfuscation beyond the classifier's static quote decoding.
The transport prefilter and its quoting-decoder markers mirror the cd-guard's strict-superset contract; both scripts' headers own the exact transport and fail-open rules.

## Shared classifier ownership

`bin/fm-vault-command-policy.mjs` imports `Lexer`, `splitProgram`, `commandPosition`, `shellInvocation`, `evalPayload`, `shellHeredocPayloads`, and `shellHereStringPayloads` from `bin/fm-arm-command-policy.mjs`.
The vault guard never duplicates shell lexing; it adds only the vault-specific decision on top of that shared classifier.
The shared lexer opens a brace group only when `{` is followed by whitespace, as bash does, so a glued `{}` such as `xargs -I {}` stays an ordinary word for every guard.

## Transport, fail-open, and fail-closed

`bin/fm-vault-pretool-check.sh` accepts the same entry forms as the cd-guard transport:

- stdin JSON at `.tool_input.command` (Claude, Codex, Cursor), `.toolInput.command` (Grok), or `.toolCall.args.CommandLine` / `.toolCall.args.command` (Antigravity);
- `--command <exact string>` (OpenCode, Pi, omp);
- `--claude` for Claude's stderr-only deny requirement;
- `--cursor` for Cursor's own decision object;
- `--agy` for Antigravity's decision object.

Transport failure - malformed or empty stdin, missing `jq`, missing Node or the policy file - fails open, exactly like the arm guard, so a broken hook never denies every shell command.
Semantic failure - malformed, unsupported, or dynamic shell that carries the infisical token - fails closed inside the policy owner, exactly like the arm guard's `unclassifiable-protected-command`.
Unlike the cd-guard there is no primary-checkout scoping: the transport fires wherever it is installed, because printing a secret is wrong everywhere.
Which sessions it is installed into is the install matrix below.

## Output contract

Identical in shape to `docs/cd-guard.md`:

- Allow returns exit 0 with both streams empty.
- Deny returns exit 2 and writes `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"[<code>] reason"}` to stderr.
- Default deny mode also writes `{"decision":"deny","reason":"[<code>] reason"}` to stdout for Grok.
- `--claude` suppresses stdout completely because Claude ignores a PreToolUse deny when stdout is nonempty.
- `--cursor` prints `{"permission":"deny","user_message":...}` on stdout and exits 0, because Cursor reads the returned object rather than the exit status.
- `--agy` prints `{"decision":"deny","reason":...}` on stdout and exits 0.
- Without `--cursor` or `--agy`, a payload carrying `cursor_version` is the Claude-settings duplicate Cursor also loads; it allows without re-classifying because the Cursor registration already decided (`bin/fm-hook-host-lib.sh` owns that predicate).

## The names-only wrapper

`bin/fm-secrets-names.sh --projectId <id> --env <slug> [--path <folder>]` is the only sanctioned listing tool.
It invokes `infisical export --format json --silent`, captures stdout, and structurally strips to name fields: an array of `{key: ...}` objects yields each `.key`, a flat object with only string values yields its keys, and ANY other shape aborts with nothing printed and a non-zero exit.
There is no raw-output fallback path; a parse failure prints nothing.
Secret values transit the wrapper's internal pipe (the CLI has no names-only fetch) but never its output.

## Install matrix

The primary firstmate and every secondmate home run from this repository, so the tracked adapter registrations cover them.
The Claude, Codex, Cursor, Grok, OpenCode, Pi, and omp registrations stand down under `FM_TASK_ID`, exactly like the sibling primary hooks, so a ship or scout task worker never runs them even when its worktree is a firstmate checkout.
Task worktrees are usually other projects, so `bin/fm-spawn.sh` adds the guard to each task worker's existing adapter wiring with the absolute checker path baked in.
A secondmate's spawn-written wiring adds no copy, because its home's tracked registrations already run the guard.

| Harness | Primary and secondmate home (tracked) | Ship or scout task worker (spawn-written) |
| --- | --- | --- |
| Claude | `.claude/settings.json` PreToolUse entry with `--claude` | `.claude/settings.local.json` PreToolUse entry with `--claude`, beside the busy-state hooks |
| Codex | `.codex/hooks.json` self-verifying PreToolUse entry | not covered: task workers launch with `--disable hooks` |
| Cursor | `.cursor/hooks.json` `preToolUse` entry with `--cursor` | not covered |
| Antigravity | `.agents/hooks.json` PreToolUse entry with `--agy`, without a task-marker stand-down, following that file's convention | not covered by spawn wiring |
| Grok | `.grok/hooks/fm-primary-vault-check.json` project hook | firstmate-owned GLOBAL hook `~/.grok/hooks/fm-vault-guard.{sh,json}`, inert unless the workspace holds the `.fm-grok-turnend` task pointer |
| OpenCode | `.opencode/plugins/fm-primary-vault-check.js`, `tool.execute.before` on 1.x and `execute.before` for the `shell` tool on 2.x | the spawn-written `.opencode/plugins/fm-busy-state.js` carries the same hooks |
| Pi, pi-signed | `.pi/extensions/fm-primary-turnend-guard.ts` `tool_call` handler | the spawn-written `state/<id>.pi-ext.ts` gains a `tool_call` handler |
| omp | `.omp/extensions/fm-primary-turnend-guard.ts` `tool_call` handler | the spawn-written `state/<id>.omp-ext.ts` gains a `tool_call` handler |

Each primary harness runs the vault guard alongside the cd-guard and watcher-arm seatbelts; they are independent checks, and any deny blocks the command.
The task-worker wiring rides files that cleanup and relaunch already own, so it adds nothing for them to learn.
Every shell variable reference in a Grok hook command carries an inline default (`${GROK_WORKSPACE_ROOT:-}`), the requirement `docs/arm-pretool-check.md` documents.
The Grok global hook needs no token registry, unlike the turn-end hook: it writes nothing, only classifies the stdin payload through the checker path baked in by the last spawning firstmate home.

### Known gaps

- Codex task workers run with the hook layer disabled so an untrusted project hook can never park them on a trust modal; the vault guard does not reopen that layer, so they run without it.
- Task workers on Cursor, Antigravity, Kimi, Gemini, and the other harnesses without spawn-written PreToolUse wiring run without the guard.
- Grok task workers on a machine whose last-spawning firstmate home was deleted: the baked checker path is gone and the global hook allows until the next Grok spawn rewrites it.
- The wrapper's `infisical export --format json` shapes were pinned against infisical 0.43.84; an upstream format change makes the wrapper abort with nothing printed, never pass values through.

## Automated validation

`tests/fm-vault-guard.test.sh` owns the acceptance matrix: deny and allow rows with their reason codes through every transport entry form, the Cursor duplicate dedupe, fail-open transport behavior, the prefilter fast path, the policy CLI contract, wrapper output-shape rows (names only, nothing on parse failure), and the spawn-written task-worker wiring for Claude, OpenCode 1 and 2, Pi, omp, Grok, and Codex, each driven with a real deny and allow payload.
`tests/fm-primary-hook-scope.test.sh` executes every tracked registration, including the vault entries, in a primary session and under `FM_TASK_ID`.

Run:

```sh
node --check bin/fm-vault-command-policy.mjs
tests/fm-vault-guard.test.sh
tests/fm-primary-hook-scope.test.sh
bin/fm-lint.sh
```

## Live validation record

A Claude Code 2.1.220 session with infisical 0.43.84 ran in a scratch git project whose `.claude/settings.local.json` carried the same Claude task-worker entry shape this document describes, the absolute checker path plus `--claude`.
Asked for two separate Bash tool calls, `infisical --version` ran and printed its version, while `infisical secrets; touch deny-executed.sentinel` was blocked before execution with a `[vault-secret-print]` hook error, and the sentinel file never appeared, so the deny stopped the whole compound line.
That record predates the Cursor and Antigravity transport modes and the move of the task-worker wiring into the busy-state files; the Claude entry shape and the checker's `--claude` contract it exercised are unchanged, and no other harness path has been observed live.
