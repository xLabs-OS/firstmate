#!/usr/bin/env bash
# Live drift guard for the Antigravity CLI adapter's vendor-controlled surface:
# process name, rendered busy/interrupt/exit behavior, and the identity-gated
# `>` composer verdict on tmux and, when herdr is installed, on Herdr.
# Opt-in because it submits real prompts (no echo provider exists for agy).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGY_BIN=$(command -v agy 2>/dev/null || true)
REAL_TMUX=$(command -v tmux 2>/dev/null || true)
HERDR_LAB_HELPER="$ROOT/bin/fm-herdr-lab.sh"
LAB=
LAB_SESSION=
AGY_VERSION=
SOCKET="fm-agy-signals-$$"
SESSION=agy-signals
TARGET="$SESSION:agy"
SUM_PROMPT='Add 12345 and 67890. Reply with exactly the sum and nothing else'

cleanup() {
  local status=$?
  trap - EXIT
  [ -n "$REAL_TMUX" ] && "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  if [ -n "$LAB_SESSION" ]; then
    "$HERDR_LAB_HELPER" teardown "$LAB_SESSION" >/dev/null || {
      printf 'not ok - could not tear down the Herdr lab session %s\n' "$LAB_SESSION" >&2
      status=1
    }
  fi
  [ -z "$LAB" ] || rm -rf -- "$LAB"
  exit "$status"
}

fail() {
  printf 'not ok - agy %s: %s\n' "${AGY_VERSION:-of unknown version}" "$1" >&2
  exit 1
}

pass() {
  printf 'ok - agy %s: %s\n' "$AGY_VERSION" "$1"
}

fm_live_gate opt-in FM_AGY_SIGNALS_LIVE agy tmux jq
[ -n "$AGY_BIN" ] || fail "agy is not installed"
AGY_VERSION=$("$AGY_BIN" --version 2>/dev/null | head -n 1)

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-agy-signals.XXXXXX") || fail "could not create the isolated agy lab"
trap cleanup EXIT
mkdir -p "$LAB/workspace"
git -C "$LAB/workspace" init -q || fail "could not initialize the isolated agy workspace"
git -C "$LAB/workspace" config user.email "guard@local" || fail "could not configure the isolated agy workspace"
git -C "$LAB/workspace" config user.name "guard" || fail "could not configure the isolated agy workspace"
git -C "$LAB/workspace" commit -q --allow-empty -m init || fail "could not seed the isolated agy workspace"
WORKSPACE=$(cd "$LAB/workspace" && pwd -P) || fail "could not resolve the isolated agy workspace"

# By default the worker runs under a throwaway HOME holding a copy of ~/.gemini
# (the method recorded in docs/verification/agy.md), so every agy write lands in
# the lab store. FM_AGY_LIVE_USE_LOGIN_HOME=1 uses the signed-in user home
# instead, which macOS needs: a copied HOME reads as signed out there. Either
# way workspace trust comes only from a session-only --settings copy, so no
# trust answer is ever written, and a trust dialog fails the guard.
AGY_HOME="$LAB/home"
if [ "${FM_AGY_LIVE_USE_LOGIN_HOME:-0}" = 1 ]; then
  AGY_HOME=$HOME
else
  mkdir -p "$AGY_HOME" || fail "could not create the throwaway agy HOME"
  [ -d "$HOME/.gemini" ] || fail "no ~/.gemini to stage for the throwaway agy HOME"
  cp -R "$HOME/.gemini" "$AGY_HOME/.gemini" || fail "could not stage the throwaway agy credential copy"
fi
AGY_SETTINGS="$LAB/settings.json"
if [ -f "$HOME/.gemini/antigravity-cli/settings.json" ]; then
  cp "$HOME/.gemini/antigravity-cli/settings.json" "$LAB/base-settings.json"
else
  printf '{}\n' > "$LAB/base-settings.json"
fi
jq --arg logical "$LAB/workspace" --arg real "$WORKSPACE" \
  '.trustedWorkspaces = (((.trustedWorkspaces // []) + [$logical, $real]) | unique)' \
  "$LAB/base-settings.json" > "$AGY_SETTINGS" \
  || fail "could not prepare session-only trust for the isolated agy workspace"
AGY_LAUNCH="HOME=\"$AGY_HOME\" $AGY_BIN --prompt-interactive \"$SUM_PROMPT\" --model gemini-3.8-flash-low --effort low --settings \"$AGY_SETTINGS\" --dangerously-skip-permissions"

# refuse_gate <screen>: a login picker or trust dialog ends the guard without
# a keystroke, since answering either could act on the operator's account. A
# signed-in agy also flashes "not signed in ... Signing in..." for about a
# second at startup, so only the picker proves it signed out.
refuse_gate() {
  local tail
  tail=$(printf '%s\n' "$1" | awk 'NF' | tail -n 8)
  case "$1" in
    *"Select login method"*)
      fail "agy is signed out under HOME=$AGY_HOME; sign in, or on macOS rerun with FM_AGY_LIVE_USE_LOGIN_HOME=1:"$'\n'"$tail" ;;
    *"Do you trust the contents of this project?"*)
      fail "agy did not honor the session-only --settings workspace trust:"$'\n'"$tail" ;;
  esac
}

# shellcheck source=/dev/null
. "$ROOT/bin/fm-busy-lib.sh"
# The tmux adapter's liveness and composer reads, pointed at this guard's
# private server.
tmux() { "$REAL_TMUX" -L "$SOCKET" "$@"; }
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-tmux-lib.sh"

"$REAL_TMUX" -L "$SOCKET" new-session -d -s "$SESSION" -n control -c "$WORKSPACE" \
  || fail "could not start the isolated tmux server"
"$REAL_TMUX" -L "$SOCKET" new-window -d -t "$SESSION:" -n agy -c "$WORKSPACE" \
  || fail "could not open the isolated agy window"

capture() {
  "$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -100 2>/dev/null || true
}

# composer_is <want> <label>: the tmux adapter's verdict, given a moment to
# settle after a redraw.
composer_is() {
  local got=''
  for _ in $(seq 1 20); do
    got=$(fm_tmux_composer_state "$TARGET")
    [ "$got" = "$1" ] && return 0
    sleep 0.5
  done
  fail "$2 read '$got' on tmux, expected $1:"$'\n'"$(capture | awk 'NF' | tail -n 6)"
}

# The launch prompt asks for a computed answer (12345+67890=80235) so the
# awaited token never appears in the echoed launch line itself, where a plain
# reply token would false-positive on the shell echo (including across tmux
# wrapped rows).
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "$AGY_LAUNCH" \
  || fail "could not type the agy launch line"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter \
  || fail "could not submit the agy launch line"

# The initial turn executes and its reply lands; the busy footer must render
# while it is in flight so the portable matcher has live text to prove.
# Trivial turns were observed taking one to two minutes (cold start plus model
# latency), so these windows are generous; the guard is opt-in.
busy_live=
for _ in $(seq 1 240); do
  screen=$(capture)
  refuse_gate "$screen"
  if printf '%s' "$screen" | fm_busy_agy_tail_busy; then busy_live=1; break; fi
  case "$screen" in *80235*|*80,235*) break ;; esac
  sleep 1
done
[ -n "$busy_live" ] || fail "fm_busy_agy_tail_busy never matched the real agy turn in flight"
pass "the real agy busy footer matches fm_busy_agy_tail_busy in flight"

for _ in $(seq 1 480); do
  screen=$(capture)
  case "$screen" in *80235*|*80,235*) break ;; esac
  sleep 0.5
done
reply=$(capture)
case "$reply" in
  *80235*|*80,235*) pass "the real agy worker processed its launch prompt" ;;
  *) fail "the real agy worker never answered its launch prompt" ;;
esac
# The reply can render while the turn is still finishing: the busy footer stays
# pinned until the idle composer replaces it, so wait for the settled idle row
# before asserting what the settled pane must not match. The wait itself
# refreshes $screen: the reply-wait loop above can legitimately break on a
# frame that still carries the pinned busy footer, and asserting on that stale
# frame would fail every run whose reply lands mid-turn.
idle_settled=
for _ in $(seq 1 120); do
  screen=$(capture)
  case "$screen" in *"? for shortcuts"*) idle_settled=1; break ;; esac
  sleep 0.5
done
[ -n "$idle_settled" ] || fail "the agy composer never settled to its idle footer after the reply"
# Scope to the visible tail the same way the owners do: mid-turn busy rows stay
# in scrollback after the turn settles and must not count as still busy.
printf '%s' "$screen" | grep -v '^[[:space:]]*$' | tail -12 | fm_busy_lines_match agy \
  && fail "harness=agy matched its own idle footer as busy" || true
printf '%s' "$screen" | fm_busy_agy_tail_busy \
  && fail "the settled agy footer still matches the busy signature" || true

# The composer after a turn holds agy's idle mode hint; only the tmux identity
# probe naming a live agy makes its `>` row readable at all.
composer_is empty "the settled agy composer"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "fm guard draft" \
  || fail "could not type an agy draft"
composer_is pending "a typed agy draft"
for _ in $(seq 1 20); do "$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" BSpace; done
composer_is empty "the cleared agy composer"
pass "the real agy composer reads empty when idle and pending with a draft on tmux"

# Interrupt a genuinely long turn: poll until busy is observed, then send
# exactly one Escape and wait only for the Interrupted row it prints; a busy
# footer that merely disappears is not cancellation and no further Escape is
# sent, so a turn that survives one Escape fails this guard.
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l \
  "Write a 1500-word essay on the history of glass" \
  || fail "could not type the long agy prompt"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter \
  || fail "could not submit the long agy prompt"
for _ in $(seq 1 100); do
  screen=$(capture)
  printf '%s' "$screen" | fm_busy_agy_tail_busy && break
  sleep 0.5
done
printf '%s' "$screen" | fm_busy_agy_tail_busy \
  || fail "the long agy turn never showed its busy footer"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Escape \
  || fail "could not send Escape to the real agy turn"
cancelled=
for _ in $(seq 1 120); do
  screen=$(capture)
  case "$screen" in *Interrupted*) cancelled=1; break ;; esac
  sleep 0.5
done
[ -n "$cancelled" ] || fail "a single Escape never cancelled the real agy turn"
pass "a single Escape cancels the real agy turn"

# The exit gate fm-control uses: /quit is typed only into a proven-empty
# composer. Once agy exits, its last frame stays above the shell prompt and
# must not read as a composer.
composer_is empty "the agy composer after the interrupt"
[ "$(fm_backend_agent_state tmux "$TARGET")" = alive ] \
  || fail "tmux liveness did not read the running agy as alive"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "/quit" \
  || fail "could not type the agy exit command"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter \
  || fail "could not submit the agy exit command"
gone=
for _ in $(seq 1 60); do
  current=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$TARGET" '#{pane_current_command}' 2>/dev/null || true)
  case "$current" in *agy*|*antigravity*) sleep 0.5 ;; *) gone=1; break ;; esac
done
[ -n "$gone" ] || fail "/quit never stopped the real agy process"
composer_is unknown "agy's leftover frame above the shell prompt"
[ "$(fm_backend_agent_state tmux "$TARGET")" = dead ] \
  || fail "tmux liveness did not read the exited agy as dead"
pass "/quit stops the real agy process: liveness reads alive then dead, and the leftover frame reads unknown"

# --- Herdr: the same verdict through Herdr's native agy identity ------------
if ! command -v herdr >/dev/null 2>&1; then
  printf '# herdr absent: the agy composer on Herdr is not verified here\n'
  exit 0
fi
# A pane identity inherited from the caller's own Herdr would place the pane
# beside it; the lab server's environment becomes every lab pane's.
unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH HERDR_SESSION
LAB_SESSION=$("$HERDR_LAB_HELPER" name agy-signals) || fail "could not name a Herdr lab session"
"$HERDR_LAB_HELPER" provision "$LAB_SESSION" > "$LAB/provision.log" 2>&1 \
  || fail "could not provision the Herdr lab session: $(cat "$LAB/provision.log")"
lab() { "$HERDR_LAB_HELPER" run "$LAB_SESSION" "$@"; }
HERDR_VERSION=$(lab status --json 2>/dev/null | jq -r '.client.version // empty')
ws=$(lab workspace create --cwd "$WORKSPACE" --label agy --no-focus | jq -r '.result.workspace.workspace_id // empty')
[ -n "$ws" ] || fail "could not create the Herdr lab workspace"
pane=$(lab tab create --workspace "$ws" --cwd "$WORKSPACE" --label agy --no-focus | jq -r '.result.root_pane.pane_id // empty')
[ -n "$pane" ] || fail "could not create the Herdr lab pane"
herdr_screen() { lab pane read "$pane" --source visible "$@" 2>/dev/null || true; }
herdr_identity() {
  lab agent get "$pane" 2>/dev/null \
    | jq -r '[.result.agent.agent // "", .result.agent.agent_status // ""] | @tsv' 2>/dev/null
}
# herdr_composer_is <want> <label>: the Herdr adapter's two-pass read (styled
# capture, then the native identity only when the verdict depends on it).
herdr_composer_is() {
  local got='' caps screen identity
  caps=$'styled=1\ncursor=0\nidentity=1\ncortex=ask'
  for _ in $(seq 1 20); do
    screen=$(herdr_screen --format ansi)
    got=$(fm_composer_classify_screen "$caps" "$screen")
    if [ "$got" = need-identity ]; then
      identity=$(herdr_identity)
      [ -n "$identity" ] || identity='probe-absent'
      got=$(fm_composer_classify_screen "$caps" "$screen" '' "$identity")
    fi
    [ "$got" = "$1" ] && return 0
    sleep 0.5
  done
  fail "$2 read '$got' on herdr $HERDR_VERSION, expected $1 (identity '$(herdr_identity)'):"$'\n'"$(herdr_screen | awk 'NF' | tail -n 6)"
}

lab pane run "$pane" "$AGY_LAUNCH" >/dev/null || fail "could not launch agy in the Herdr lab pane"
settled=
for _ in $(seq 1 240); do
  screen=$(herdr_screen)
  refuse_gate "$screen"
  case "$screen" in *80235*"? for shortcuts"*|*80,235*"? for shortcuts"*) settled=1; break ;; esac
  sleep 1
done
[ -n "$settled" ] || fail "agy never settled after its reply on herdr $HERDR_VERSION"
herdr_composer_is empty "the settled agy composer"
lab pane send-text "$pane" "fm guard draft" >/dev/null || fail "could not type an agy draft on Herdr"
herdr_composer_is pending "a typed agy draft"
for _ in $(seq 1 20); do lab pane send-keys "$pane" backspace >/dev/null; done
herdr_composer_is empty "the cleared agy composer"
lab pane send-text "$pane" "/quit" >/dev/null || fail "could not type the agy exit command on Herdr"
lab pane send-keys "$pane" enter >/dev/null || fail "could not submit the agy exit command on Herdr"
gone=
for _ in $(seq 1 60); do
  case "$(herdr_identity)" in agy*) sleep 0.5 ;; *) gone=1; break ;; esac
done
[ -n "$gone" ] || fail "/quit never ended the agy registration on herdr $HERDR_VERSION"
herdr_composer_is unknown "agy's leftover frame above the shell prompt"
pass "on herdr $HERDR_VERSION the agy composer reads empty idle, pending with a draft, and unknown after /quit"
