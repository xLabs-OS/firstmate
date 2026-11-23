#!/usr/bin/env bash
# tests/fm-resume-session-start.test.sh - a resumed Claude primary whose lock
# holder is gone gets exactly one typed session-start prompt once its own pane
# is idle with an empty composer (bin/fm-resume-session-start.sh).
#
# Each case runs a private tmux server (tmux -L <socket>) whose pane is a fake
# Claude: bash under the name `claude`, drawing an agent composer row (and a
# Claude busy footer while $HOME_DIR/busy exists) and logging every submitted
# line. The SessionStart hook runs as that fake Claude's child, exactly as a
# real resume runs it, so the session ancestry, the inherited TMUX_PANE, and
# the pane proof are the real ones. Nothing touches a live pane or home.
# shellcheck disable=SC2016 # single-quoted scripts and literals expand in their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

REAL_TMUX=$(command -v tmux)
TMP_ROOT=$(fm_test_tmproot fm-resume-session-start)
SOCKET="fm-resume-$$"
SHIM="$TMP_ROOT/shim"
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$SHIM" "$FAKEBIN"
printf '#!/usr/bin/env bash\nexec %q -L %q "$@"\n' "$REAL_TMUX" "$SOCKET" > "$SHIM/tmux"
chmod +x "$SHIM/tmux"
ln -s /bin/bash "$FAKEBIN/claude"
fm_git_identity fmtest fmtest@example.invalid

suite_cleanup() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap suite_cleanup EXIT

# The fake Claude's screen and hook runner. It redraws when its busy file
# appears or goes, and runs the SessionStart hook as its own child when the
# test drops a hook request naming the source.
LOOP="$TMP_ROOT/fake-claude-loop.sh"
cat > "$LOOP" <<'LOOP'
home=$1 root=$2
buf= drawn=
# Rows are rewritten in place, as a TUI redraws its footer: clearing the whole
# screen would push the old footer into tmux history, which a capture still reads.
draw() {
  local state=idle footer=
  [ ! -e "$home/busy" ] || { state=busy; footer='✻ Working… (esc to interrupt)'; }
  printf '\033[H\033[2K%s\n\033[2K\n\033[2K\xe2\x9d\xaf %s' "$footer" "$buf"
  drawn=$state
}
draw
while :; do
  if [ -e "$home/hook.request" ]; then
    source=$(cat "$home/hook.request")
    rm -f "$home/hook.request"
    printf '{"hook_event_name":"SessionStart","source":"%s"}' "$source" \
      | FM_ROOT_OVERRIDE="$root" FM_HOME="$root" "$root/real-bin/fm-sessionstart-run.sh" > "$home/hook.out" 2>&1
    printf '%s\n' "$?" > "$home/hook.rc"
  fi
  state=idle
  [ ! -e "$home/busy" ] || state=busy
  [ "$state" = "$drawn" ] || draw
  if IFS= read -r -s -n 1 -t 1 ch; then
    case "$ch" in
      '') printf '%s\n' "$buf" >> "$home/submitted.log"; buf=; draw ;;
      $'\177') buf=${buf%?}; draw ;;
      *) buf=$buf$ch; draw ;;
    esac
  fi
done
LOOP

# new_case <name> -> sets HOME_DIR: a genuine primary checkout whose lock names
# a holder that is gone, and a fake Claude pane for it.
new_case() {
  HOME_DIR="$TMP_ROOT/$1"
  mkdir -p "$HOME_DIR/bin" "$HOME_DIR/state"
  git init -q "$HOME_DIR"
  git -C "$HOME_DIR" commit -q --allow-empty -m init
  : > "$HOME_DIR/AGENTS.md"
  ln -s "$ROOT/bin" "$HOME_DIR/real-bin"
  : > "$HOME_DIR/submitted.log"
  bash -c 'printf "%s\n" "$$"' > "$HOME_DIR/state/.lock"
  # The pane gets a clean environment: no Claude session, task, or pane
  # identity of the process running this suite may leak into it.
  env -i HOME="$HOME_DIR" PATH="$SHIM:$FAKEBIN:$PATH" TERM=xterm-256color LANG=en_US.UTF-8 \
    FM_RESUME_SESSION_START_POLL=1 FM_RESUME_SESSION_START_WAIT=60 \
    "$REAL_TMUX" -L "$SOCKET" new-session -d -s "$1" -x 160 -y 40 \
    "exec $FAKEBIN/claude $LOOP $HOME_DIR $HOME_DIR" \
    || fail "fixture: could not start the fake Claude pane"
  PANE=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$1" '#{pane_id}')
  wait_for 50 pane_shows_composer || fail "fixture: the fake Claude never drew its composer: $("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$PANE" 2>&1)"
}

wait_for() {  # <polls of 0.1s> <command...>
  local limit=$1 i=0
  shift
  while [ "$i" -lt "$limit" ]; do
    "$@" && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

pane_shows_composer() { "$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$PANE" | grep -q '❯'; }
run_hook() {  # <source>
  rm -f "$HOME_DIR/hook.rc"
  printf '%s\n' "$1" > "$HOME_DIR/hook.request"
  wait_for 300 test -s "$HOME_DIR/hook.rc" || fail "the SessionStart hook never finished"
}
submissions() { grep -c . "$HOME_DIR/submitted.log" | tr -d ' '; }
marker() { cut -f3 "$HOME_DIR/state/.resume-session-start" 2>/dev/null; }

test_resumed_primary_with_a_dead_holder_gets_one_prompt_once_idle() {
  local line record kind
  new_case resumed
  : > "$HOME_DIR/busy"
  wait_for 30 sh -c "$REAL_TMUX -L $SOCKET capture-pane -p -t $PANE | grep -q 'esc to interrupt'" \
    || fail "fixture: the busy footer never rendered"
  run_hook resume
  assert_grep 'bin/fm-session-start.sh' "$HOME_DIR/hook.out" "the resume must still print the session-start nudge"
  [ "$(marker)" = waiting ] || fail "the resumed session should be armed for one prompt, marker: $(marker)"
  sleep 4
  [ "$(submissions)" = 0 ] || fail "nothing may be typed while the pane is busy: $(cat "$HOME_DIR/submitted.log")"
  rm -f "$HOME_DIR/busy"
  wait_for 150 sh -c '[ "$(grep -c . "$1")" -ge 1 ]' _ "$HOME_DIR/submitted.log" \
    || fail "the idle resumed pane never received its session-start prompt: $(cat "$HOME_DIR/state/.resume-session-start.log" 2>/dev/null)"
  line=$(head -n 1 "$HOME_DIR/submitted.log")
  record=${line#*"read '"}
  record=${record%%"' and handle"*}
  case "$record" in
    "$HOME_DIR"/state/operational-inbox/*.msg) ;;
    *) fail "the prompt must be a doorbell naming this home's operational record: $line" ;;
  esac
  kind=$(printf '%s' "$line" | FM_HOME="$HOME_DIR" "$ROOT/bin/fm-operational-input.sh" doorbell-kind) \
    || fail "the doorbell must verify against this home's record: $line"
  [ "$kind" = session-start ] || fail "the prompt must be a session-start input, got: $kind"
  assert_grep 'Run `bin/fm-session-start.sh` now' "$record" "the record must carry the fixed session-start text"
  wait_for 50 sh -c '[ "$(cut -f3 "$1")" = submitted:empty ]' _ "$HOME_DIR/state/.resume-session-start" \
    || fail "the marker must record the confirmed submission, got: $(marker)"
  # The same process resumes again: no second waiter, no second prompt.
  run_hook resume
  sleep 4
  [ "$(submissions)" = 1 ] || fail "a resumed process must get at most one prompt: $(cat "$HOME_DIR/submitted.log")"
  pass "a resumed primary whose lock holder is gone gets exactly one session-start prompt, only once idle"
}

test_live_lock_holder_is_never_typed_into() {
  local holder
  new_case live-holder
  "$FAKEBIN/claude" -c 'sleep 60; :' &
  holder=$!
  printf '%s\n' "$holder" > "$HOME_DIR/state/.lock"
  run_hook resume
  assert_grep 'bin/fm-session-start.sh' "$HOME_DIR/hook.out" "the nudge itself is unchanged"
  [ ! -e "$HOME_DIR/state/.resume-session-start" ] || fail "a home whose lock a live process holds must not be armed"
  sleep 3
  [ "$(submissions)" = 0 ] || fail "a home held by a live process must never be typed into"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "a resume while a live process holds the lock types nothing"
}

test_a_normal_session_start_is_unchanged() {
  new_case startup
  run_hook startup
  [ ! -e "$HOME_DIR/state/.resume-session-start" ] || fail "a normal startup must not arm a resume prompt"
  sleep 3
  [ "$(submissions)" = 0 ] || fail "a normal startup must never be typed into"
  pass "a session that started normally is untouched"
}

fm_test_run \
  test_resumed_primary_with_a_dead_holder_gets_one_prompt_once_idle \
  test_live_lock_holder_is_never_typed_into \
  test_a_normal_session_start_is_unchanged
