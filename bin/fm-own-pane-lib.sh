#!/usr/bin/env bash
# fm-own-pane-lib.sh - the single owner of "may Firstmate type into the Claude
# pane this process inherited, right now?", for the two private Claude
# primary self-delivery owners: the acknowledged hand-back retry
# (bin/fm-supervision-handoff.sh) and the resumed-session start prompt
# (bin/fm-resume-session-start.sh).
#
# Only the pane identity the pane runtime injected is trusted, mirroring
# bin/fm-supervisor-target-lib.sh's discovery order: TMUX_PANE for tmux, or
# HERDR_ENV+HERDR_PANE_ID for herdr, in the session HERDR_SESSION names
# (including the fm-remote session remote homes run under) or, where herdr
# injects no session name, the default session proven by the injected socket
# (fm_own_pane_herdr_session). An explicit target
# variable is deliberately NOT honored - a self-delivery must never reach a
# pane another home or a stray environment configured.
#
# The proof, all of it required: on tmux the pane's pid must be an ancestor
# of (or be) the session pid and that session must still be in the terminal's
# foreground group; on herdr the server must be running, the pane's own
# process-info must show the same ancestor-or-self and foreground-group facts,
# and the pane's registered agent identity must be claude. In both transports
# the session pid must be a live harness, the agent must read idle (on herdr
# both the native and the rendered state), and the composer must be positively
# empty. Busy, unknown, or pending input is never overwritten. No terminal
# text proves acknowledgement; the backend submit primitive owns Enter
# retries and returns its own verdict.
#
# Requires bin/fm-backend.sh with the tmux backend sourced and
# bin/fm-session-lock-lib.sh. Bash 3.2 compatible; no side effects on source.

FM_OWN_PANE_TRANSPORT=
FM_OWN_PANE_TARGET=

# Set FM_OWN_PANE_TRANSPORT and FM_OWN_PANE_TARGET from the injected pane
# identity, sourcing the herdr backend when that is the transport. Returns 1,
# leaving both empty, when the runtime injected none or herdr cannot load.
fm_own_pane_resolve() {
  FM_OWN_PANE_TRANSPORT=
  FM_OWN_PANE_TARGET=
  if [ -n "${TMUX_PANE:-}" ]; then
    FM_OWN_PANE_TRANSPORT=tmux
    FM_OWN_PANE_TARGET=$TMUX_PANE
  elif [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_PANE_ID:-}" ]; then
    fm_backend_source herdr || return 1
    fm_own_pane_herdr_session || return 1
    FM_OWN_PANE_TRANSPORT=herdr
    FM_OWN_PANE_TARGET="$FM_OWN_PANE_HERDR_SESSION:$HERDR_PANE_ID"
  fi
  [ -n "$FM_OWN_PANE_TRANSPORT" ]
}

# The herdr session this pane belongs to, into FM_OWN_PANE_HERDR_SESSION.
# Herdr 0.7.5 injects HERDR_SESSION, which names it. Herdr 0.9.3 injects no
# session name, only HERDR_SOCKET_PATH, so the session falls back to herdr's
# own default (bin/backends/herdr.sh fm_backend_herdr_session) and is accepted
# only when that session's running server owns the injected socket: pane ids
# restart at the same low numbers in every session, so an unbound default
# could name an unrelated pane.
FM_OWN_PANE_HERDR_SESSION=
fm_own_pane_herdr_session() {
  local claimed expected
  FM_OWN_PANE_HERDR_SESSION=
  if [ -n "${HERDR_SESSION:-}" ]; then
    FM_OWN_PANE_HERDR_SESSION=$HERDR_SESSION
    return 0
  fi
  [ -n "${HERDR_SOCKET_PATH:-}" ] || return 1
  claimed=$(fm_backend_herdr_canonical_socket_path "$HERDR_SOCKET_PATH") || return 1
  expected=$(fm_backend_herdr_presentation_session_socket_path "$(fm_backend_herdr_session)") || return 1
  [ "$claimed" = "$expected" ] || return 1
  FM_OWN_PANE_HERDR_SESSION=$(fm_backend_herdr_session)
}

# True when the resolved pane is proven to be <session-pid>'s own Claude pane,
# idle, with an empty composer (header). Call fm_own_pane_resolve first.
fm_own_pane_claude_ready() {  # <session-pid>
  local session=$1 pane_pid ancestor pgid tpgid agent_out h_session h_pane
  case "$FM_OWN_PANE_TRANSPORT" in
    tmux)
      pane_pid=$(tmux display-message -p -t "$FM_OWN_PANE_TARGET" '#{pane_pid}' 2>/dev/null) || pane_pid=
      ancestor=$session
      case "$pane_pid" in ''|*[!0-9]*) ancestor= ;; esac
      while [ -n "$ancestor" ] && [ "$ancestor" != 1 ] && [ "$ancestor" != "$pane_pid" ]; do
        ancestor=$(ps -o ppid= -p "$ancestor" 2>/dev/null | tr -d ' ')
      done
      read -r pgid tpgid < <(ps -o pgid=,tpgid= -p "$session" 2>/dev/null) || pgid=
      [ -n "$ancestor" ] && [ "$ancestor" = "$pane_pid" ] \
        && [ -n "$pgid" ] && [ "$pgid" = "$tpgid" ] && [ "$pgid" -gt 0 ] 2>/dev/null \
        && fm_harness_pid_alive "$session" \
        && [ "$(fm_pane_busy_state "$FM_OWN_PANE_TARGET" claude 2>/dev/null)" = idle ] \
        && [ "$(fm_backend_composer_state tmux "$FM_OWN_PANE_TARGET" 2>/dev/null)" = empty ]
      ;;
    herdr)
      fm_backend_herdr_parse_target "$FM_OWN_PANE_TARGET" \
        && [ "$(fm_backend_herdr_server_running_state "$FM_BACKEND_HERDR_SESSION")" = running ] \
        || return 1
      h_session=$FM_BACKEND_HERDR_SESSION
      h_pane=$FM_BACKEND_HERDR_PANE
      # One read carries both halves of the registered-identity proof: the
      # pane's agent must be claude, and any session binding it carries must
      # be claude's own - a foreign label or binding never delivers.
      agent_out=$(fm_backend_herdr_cli "$h_session" agent get "$h_pane" 2>/dev/null) || agent_out=
      fm_backend_herdr_pane_owns_session "$h_session" "$h_pane" "$session" \
        && [ "$(printf '%s' "$agent_out" | jq -r '.result.agent.agent // empty' 2>/dev/null)" = claude ] \
        && printf '%s' "$agent_out" | jq -er '(.result.agent.agent_session.agent // "claude") == "claude"' >/dev/null 2>&1 \
        && fm_harness_pid_alive "$session" \
        && [ "$(fm_backend_herdr_busy_state "$FM_OWN_PANE_TARGET" 2>/dev/null)" = idle ] \
        && [ "$(fm_backend_herdr_rendered_busy_state "$FM_OWN_PANE_TARGET" claude 2>/dev/null)" = idle ] \
        && [ "$(fm_backend_composer_state herdr "$FM_OWN_PANE_TARGET" 2>/dev/null)" = empty ]
      ;;
    *) return 1 ;;
  esac
}

# Type <text> into the resolved pane once and submit it, printing the backend
# submit primitive's verdict (exact `empty` is a confirmed submission).
fm_own_pane_submit() {  # <text>
  local verdict
  verdict=$(fm_backend_send_text_submit "$FM_OWN_PANE_TRANSPORT" "$FM_OWN_PANE_TARGET" "$1" 2 0.2 0.2 2>/dev/null) \
    || verdict=unconfirmed
  printf '%s' "$verdict"
}
