#!/usr/bin/env bash
# agy (Antigravity CLI) process identity, shared by harness detection, the
# session-lock ancestry walk, and agent liveness, plus the agy primary's
# turn-active stamp below. This file has no side effects on source.
#
# The same binary reports different process names:
#   - `agy` when started through that name (verified, agy 1.2.0 on Linux:
#     comm=agy with argv[0]=agy);
#   - `antigravity` when started through its real file name, which a mise
#     install ships as .../antigravity-cli/<ver>/antigravity with `agy` a
#     symlink to it (verified, agy 1.5.6 via mise) and which the Homebrew
#     wrapper launches on macOS (verified, agy 1.5.20);
#   - `exe` for its Linux command-sandbox init, re-executed through
#     /proc/self/exe while argv[0] keeps the binary path;
#   - `agy.<n>.old` or `antigravity.<n>.old` once a self-update has renamed
#     the running binary (docs/verification/agy.md).
# `agy` and `antigravity` are accepted as exact names, and the self-update
# names only in that anchored `<name>.*.old` shape. `exe` is generic, so
# it counts only with CLI evidence in argv[0]: a basename of exactly `agy`, or
# a path component named exactly `antigravity-cli`. A bare `exe` with no
# argv[0] is never agy.
fm_agy_process_matches() {  # <comm> <argv0>
  local comm=${1:-} argv0=${2:-}
  case "${comm##*/}" in
    agy|antigravity|agy.*.old|antigravity.*.old) return 0 ;;
    exe) ;;
    *) return 1 ;;
  esac
  [ -n "$argv0" ] || return 1
  [ "${argv0##*/}" = agy ] && return 0
  case "/$argv0/" in
    */antigravity-cli/*) return 0 ;;
  esac
  return 1
}

# state/.agy-turn-active: written when an agy primary turn starts on a
# supervision hand-off (bin/fm-agy-rewake.sh delivering a wake,
# bin/fm-turnend-guard-agy.sh continuing the turn) and removed when that
# session's Stop hook runs or wake delivery fails. Two lines, mode 0600,
# replaced atomically: pid=<session-lock pid> and opened=<epoch>.
# bin/fm-guard.sh reads it to tell a long handling turn, during which no
# watcher runs and the beacon ages past grace, from a supervision lapse.
fm_agy_turn_stamp() {  # <state> <lock-pid>
  local tmp
  case "${2:-}" in ''|*[!0-9]*) return 1 ;; esac
  tmp=$(umask 077; mktemp "$1/.agy-turn-active.XXXXXX" 2>/dev/null) || return 1
  if printf 'pid=%s\nopened=%s\n' "$2" "$(date +%s)" >"$tmp" 2>/dev/null \
    && mv -f "$tmp" "$1/.agy-turn-active" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  return 1
}

fm_agy_turn_clear() {  # <state>
  rm -f "$1/.agy-turn-active" 2>/dev/null || true
}

# Print the stamp's pid, or return 1 for an absent or malformed stamp.
fm_agy_turn_stamp_pid() {  # <state>
  local file=$1/.agy-turn-active pid opened
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  { IFS= read -r pid && IFS= read -r opened && ! IFS= read -r _; } <"$file" || return 1
  case "$pid" in pid=[0-9]*) pid=${pid#pid=} ;; *) return 1 ;; esac
  case "$opened" in opened=[0-9]*) opened=${opened#opened=} ;; *) return 1 ;; esac
  case "$pid$opened" in *[!0-9]*) return 1 ;; esac
  printf '%s\n' "$pid"
}
