#!/usr/bin/env bash
# agy (Antigravity CLI) process identity, shared by harness detection, the
# session-lock ancestry walk, and agent liveness. This file has no side effects
# on source.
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
