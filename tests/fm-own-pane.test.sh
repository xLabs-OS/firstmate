#!/usr/bin/env bash
# tests/fm-own-pane.test.sh - which herdr session bin/fm-own-pane-lib.sh trusts
# for the pane this process inherited. A fake herdr answers `session list`
# with one running session and its socket, so the cases drive the real
# resolution: the injected session name wins, and without one (herdr 0.9.3)
# the default session is accepted only when its server owns the injected
# socket. tmux resolution is covered by tests/fm-resume-session-start.test.sh.
# shellcheck disable=SC2016 # single-quoted scripts expand in their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-own-pane)
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN" "$TMP_ROOT/run/default" "$TMP_ROOT/run/other"
DEFAULT_SOCKET="$TMP_ROOT/run/default/herdr.sock"
OTHER_SOCKET="$TMP_ROOT/run/other/herdr.sock"
cat > "$FAKEBIN/herdr" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  'session list') printf '{"sessions":[{"name":"default","running":true,"socket_path":"%s"}]}\n' '$DEFAULT_SOCKET' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$FAKEBIN/herdr"

# resolve [VAR=value...]: run the resolution in a clean environment carrying
# only the given pane variables, printing "<transport> <target>" or "refused".
resolve() {
  env -i HOME="$TMP_ROOT" PATH="$FAKEBIN:$PATH" HERDR_ENV=1 HERDR_PANE_ID=w1:p2 "$@" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-session-lock-lib.sh"
    . "$1/bin/fm-backend.sh"
    . "$1/bin/fm-own-pane-lib.sh"
    fm_backend_source tmux || exit 3
    if fm_own_pane_resolve; then
      printf "%s %s\n" "$FM_OWN_PANE_TRANSPORT" "$FM_OWN_PANE_TARGET"
    else
      echo refused
    fi' _ "$ROOT"
}

test_an_injected_session_name_is_used() {
  local out
  out=$(resolve HERDR_SESSION=fm-remote)
  [ "$out" = "herdr fm-remote:w1:p2" ] || fail "an injected session name must name the pane's session, got: $out"
  pass "own pane: an injected herdr session name is used as given"
}

test_the_default_session_needs_its_socket() {
  local out
  out=$(resolve HERDR_SOCKET_PATH="$DEFAULT_SOCKET")
  [ "$out" = "herdr default:w1:p2" ] || fail "a pane on the default server's socket must resolve there, got: $out"
  out=$(resolve HERDR_SOCKET_PATH="$OTHER_SOCKET")
  [ "$out" = refused ] || fail "a pane on another server must not be bound to the default session, got: $out"
  out=$(resolve)
  [ "$out" = refused ] || fail "a pane with no session name and no socket must be refused, got: $out"
  pass "own pane: without a session name, only the default server's own socket binds the pane"
}

test_no_pane_identity_resolves_nothing() {
  local out
  out=$(env -i HOME="$TMP_ROOT" PATH="$FAKEBIN:$PATH" bash -c '
    . "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-session-lock-lib.sh"; . "$1/bin/fm-backend.sh"; . "$1/bin/fm-own-pane-lib.sh"
    fm_backend_source tmux || exit 3
    fm_own_pane_resolve && echo resolved || echo refused' _ "$ROOT")
  [ "$out" = refused ] || fail "a process with no injected pane must resolve nothing, got: $out"
  pass "own pane: no injected pane identity resolves nothing"
}

fm_test_run \
  test_an_injected_session_name_is_used \
  test_the_default_session_needs_its_socket \
  test_no_pane_identity_resolves_nothing
