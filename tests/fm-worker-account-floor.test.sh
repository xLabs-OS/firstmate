#!/usr/bin/env bash
# Behavior tests for bin/fm-worker-account-floor.sh: a running Claude ship or
# scout whose login falls to the usage floor is moved, between steps, to the
# declared login with the most left, and nothing else is touched.
#
# quota-axi is faked the way the real multi-lane read answers (one lane per
# login holding <dir>/pct, the default login at $HOME/.claude), claude answers
# `auth status` from the root's stored login, and the relaunch owner
# (bin/fm-control.sh) through the script's documented
# FM_WORKER_ACCOUNT_FLOOR_CONTROL_BIN override, which logs its call and
# records the new account the way a real relaunch does. Idle and busy come from
# the Claude hook busy record the real classifier reads.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

FLOOR="$ROOT/bin/fm-worker-account-floor.sh"
TMP_ROOT=$(fm_test_tmproot fm-worker-account-floor)
unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CONFIG_DIR

# new_home <name> -> sets CASE HOME_DIR FAKEBIN; one home with its fakes.
new_home() {
  CASE="$TMP_ROOT/$1"
  HOME_DIR="$CASE/home"
  FAKEBIN="$CASE/fakebin"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$FAKEBIN" "$CASE/user-home"
  cat > "$FAKEBIN/quota-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${QUOTA_AXI_CLAUDE_PROFILES-unset}" >> '$CASE/quota-reads'
lane() {
  [ -f "\$1/pct" ] || return 0
  jq -cn --arg path "\$1" --argjson pct "\$(cat "\$1/pct")" '{provider: "claude", accountKey: \$path,
    accountLocator: {kind: "config-dir", path: \$path},
    quotaSemantics: {status: "known", effectiveAvailability: [{scope: "all_models", status: "known",
      effectivePercentRemaining: \$pct, runway: {status: "through_reset"}, selection: {spendPriority: 0.5}}]}}'
}
{
  lane "\$HOME/.claude"
  IFS=: read -r -a dirs <<< "\${QUOTA_AXI_CLAUDE_PROFILES:-}"
  for dir in "\${dirs[@]}"; do [ -z "\$dir" ] || lane "\$dir"; done
} | jq -s '{schemaVersion: 6, providers: .}'
SH
  cat > "$FAKEBIN/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && [ "${2:-}" = status ] || exit 0
[ -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" ]
SH
  cat > "$FAKEBIN/fm-control.sh" <<SH
#!/usr/bin/env bash
printf '%s|%s\n' "\$FM_HOME" "\$*" >> '$CASE/control.log'
[ "\${5:-}" != --note-file ] || cp "\$6" '$CASE/note'
[ ! -e '$CASE/control.fail' ] || { echo "error: control refused"; exit 1; }
meta="\$FM_HOME/state/\$1.meta"
grep -v '^account=' "\$meta" > "\$meta.tmp"
printf 'account=%s\n' "\$4" >> "\$meta.tmp"
mv "\$meta.tmp" "\$meta"
SH
  chmod +x "$FAKEBIN"/*
}

# login <dir> <percent-left> [signed-out]: a declared login and its reading.
login() {
  mkdir -p "$1"
  printf '%s\n' "$2" > "$1/pct"
  [ "${3:-}" = signed-out ] || printf '{}\n' > "$1/.credentials.json"
}

declare_floor_list() { printf '%s\n' "$@" > "$HOME_DIR/config/worker-claude-accounts"; }

# worker <id> <account> [kind] [harness] [busy-state]: a local task of this
# home recorded on <account>, idle unless told otherwise.
worker() {
  local id=$1 account=$2 kind=${3:-ship} harness=${4:-claude} busy=${5:-idle} home=${6:-$HOME_DIR}
  fm_write_meta "$home/state/$id.meta" "window=fm:fm-$id" "endpoint_task_id=$id" \
    "worktree=$CASE/wt-$id" "kind=$kind" "harness=$harness" "branch=fm/$id" "account=$account"
  printf 'gen1\n' > "$home/state/$id.busy-gen"
  set_busy "$id" "$busy" "$home"
  printf 'working [at=1]: setup done\n' > "$home/state/$id.status"
}

set_busy() {  # <id> <idle|busy> [home]
  printf 'v1 gen=gen1 seq=3 state=%s source=claude-hook event=Stop ts=%s\n' "$2" "$(date +%s)" \
    > "${3:-$HOME_DIR}/state/$1.busy-gen.tmp"
  mv "${3:-$HOME_DIR}/state/$1.busy-gen.tmp" "${3:-$HOME_DIR}/state/$1.busy-state"
}

run_floor() {  # <verb> [home]
  local home=${2:-$HOME_DIR}
  env -u FM_HOME -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_HOME="$home" HOME="$CASE/user-home" PATH="$FAKEBIN:$PATH" \
    FM_WORKER_ACCOUNT_FLOOR_CONTROL_BIN="$FAKEBIN/fm-control.sh" \
    "$FLOOR" "$1"
}

reports() { cat "$HOME_DIR/state"/.worker-account-floor-report-* 2>/dev/null; }
clear_reports() { rm -f "$HOME_DIR/state"/.worker-account-floor-report-*; }
control_calls() { cat "$CASE/control.log" 2>/dev/null; }

test_a_worker_under_the_floor_moves_to_the_login_with_most_left() {
  local out
  new_home move
  login "$CASE/max3" 8
  login "$CASE/max2" 80
  login "$CASE/user-home/.claude" 40
  declare_floor_list ordinary "$CASE/max2" "$CASE/max3"
  worker low "$CASE/max3"
  run_floor sweep
  [ "$(control_calls)" = "$HOME_DIR|low relaunch --account $CASE/max2 --note-file $(sed -n 's/.*--note-file //p' "$CASE/control.log")" ] \
    || fail "the low worker should be relaunched once on the login with most left: $(control_calls)"
  assert_grep "account=$CASE/max2" "$HOME_DIR/state/low.meta" "the relaunch should record the new login"
  assert_grep "had 8% left" "$CASE/note" "the note should say why the worker moved"
  assert_grep "Continue the task from those records" "$CASE/note" "the note should tell the worker to continue from its records"
  assert_grep "from=$CASE/max3" "$HOME_DIR/state/low.account-floor" "the move record should name the old login"
  assert_contains "$(reports)" "moved low from $CASE/max3 (8% left) to $CASE/max2 (80% left)" "the move should be reported"
  out=$(run_floor tick)
  assert_contains "$out" "moved low from $CASE/max3" "the tick should print the published move"
  assert_grep "check: worker-account-floor: moved low" "$HOME_DIR/state/.wake-queue" "the tick should record the move as a wake"
  [ -z "$(reports)" ] || fail "the tick should remove the reports it recorded"
  pass "a worker at or under the floor moves to the declared login with the most left"
}

test_a_healthy_worker_and_non_candidates_are_untouched() {
  new_home healthy
  login "$CASE/max3" 50
  login "$CASE/max2" 90
  declare_floor_list "$CASE/max2" "$CASE/max3"
  worker fine "$CASE/max3"
  run_floor sweep
  [ -z "$(control_calls)" ] || fail "a healthy worker must not be relaunched: $(control_calls)"
  [ -z "$(reports)" ] || fail "a healthy fleet must report nothing: $(reports)"
  printf '5\n' > "$CASE/max3/pct"
  rm -f "$HOME_DIR/state/fine.meta" "$CASE/quota-reads"
  worker codex-task "$CASE/max3" ship codex
  worker lead "$CASE/max3" secondmate
  worker finished "$CASE/max3"
  printf 'done [at=2]: ready in branch fm/finished\n' >> "$HOME_DIR/state/finished.status"
  worker parked "$CASE/max3"
  : > "$HOME_DIR/state/parked.review-park"
  worker unlisted "$CASE/other"
  worker remote "$CASE/max3"
  echo "remote_host=box" >> "$HOME_DIR/state/remote.meta"
  run_floor sweep
  [ -z "$(control_calls)" ] || fail "a non-Claude, lead, finished, parked, unlisted, or remote task must not be relaunched: $(control_calls)"
  assert_absent "$CASE/quota-reads" "with no candidate the sweep must make no quota read"
  pass "a healthy worker and every non-candidate task are left alone, with no quota read when none is a candidate"
}

test_no_login_clears_the_floor() {
  local first
  new_home none
  login "$CASE/max3" 4
  login "$CASE/max2" 10
  login "$CASE/spare" 60 signed-out
  declare_floor_list "$CASE/max2" "$CASE/max3" "$CASE/spare"
  worker a "$CASE/max3"
  worker b "$CASE/max2"
  run_floor sweep
  [ -z "$(control_calls)" ] || fail "nothing may be relaunched when no login clears the floor: $(control_calls)"
  first=$(reports)
  assert_contains "$first" "no Claude login clears the 10% floor for a b, so none was moved: $CASE/max2 10% left; $CASE/max3 4% left (under the floor); $CASE/spare 60% left, sign-in failed" \
    "one line should name every login's reading"
  [ "$(reports | wc -l | tr -d ' ')" = 1 ] || fail "exactly one line should be published: $first"
  clear_reports
  run_floor sweep
  [ -z "$(reports)" ] || fail "the same waiting workers must not be reported again: $(reports)"
  printf '50\n' > "$CASE/max2/pct"
  run_floor sweep
  assert_contains "$(control_calls)" "a relaunch --account $CASE/max2" "a login clearing the floor later should move the waiting worker"
  pass "with no login above the floor nothing moves and one line names every reading, once"
}

test_a_busy_worker_waits_until_it_is_between_steps() {
  new_home busy
  login "$CASE/max3" 6
  login "$CASE/max2" 70
  declare_floor_list "$CASE/max2" "$CASE/max3"
  worker busy "$CASE/max3" ship claude busy
  run_floor sweep
  [ -z "$(control_calls)" ] || fail "a busy worker must not be relaunched: $(control_calls)"
  assert_absent "$HOME_DIR/state/busy.account-floor" "a waiting worker must not get a move record"
  set_busy busy idle
  mkdir -p "$HOME_DIR/state/busy.inbox"
  : > "$HOME_DIR/state/busy.inbox/001.msg"
  run_floor sweep
  [ -z "$(control_calls)" ] || fail "a worker with a waiting instruction must not be relaunched: $(control_calls)"
  rm "$HOME_DIR/state/busy.inbox/001.msg"
  run_floor sweep
  assert_contains "$(control_calls)" "busy relaunch --account $CASE/max2" "the worker should move once it is between steps"
  pass "a busy worker, or one with a waiting instruction, waits for a later sweep"
}

test_no_double_relaunch() {
  new_home double
  login "$CASE/max3" 6
  login "$CASE/max2" 70
  declare_floor_list "$CASE/max2" "$CASE/max3"
  worker w "$CASE/max3"
  touch "$CASE/control.fail"
  run_floor sweep
  assert_contains "$(reports)" "could not move w from $CASE/max3 to $CASE/max2: error: control refused" "a failed move should be reported"
  assert_present "$HOME_DIR/state/w.account-floor" "the move record is written before the relaunch"
  rm "$CASE/control.fail"
  run_floor sweep
  run_floor sweep
  [ "$(control_calls | wc -l | tr -d ' ')" = 1 ] || fail "a task must be relaunched at most once inside the cooldown: $(control_calls)"
  env -u FM_HOME FM_HOME="$HOME_DIR" HOME="$CASE/user-home" PATH="$FAKEBIN:$PATH" \
    FM_WORKER_ACCOUNT_FLOOR_CONTROL_BIN="$FAKEBIN/fm-control.sh" FM_WORKER_ACCOUNT_FLOOR_COOLDOWN=0 \
    "$FLOOR" sweep
  [ "$(control_calls | wc -l | tr -d ' ')" = 2 ] || fail "after the cooldown the task may move again: $(control_calls)"
  pass "a task the floor moved, or tried to, is not relaunched again inside the cooldown"
}

test_another_homes_worker_is_never_touched() {
  local other
  new_home homes
  other="$CASE/other-home"
  mkdir -p "$other/state" "$other/config"
  login "$CASE/max3" 3
  login "$CASE/max2" 70
  declare_floor_list "$CASE/max2" "$CASE/max3"
  printf '%s\n' "$CASE/max2" "$CASE/max3" > "$other/config/worker-claude-accounts"
  worker mine "$CASE/max3"
  worker theirs "$CASE/max3" ship claude idle "$other"
  run_floor sweep
  assert_contains "$(control_calls)" "$HOME_DIR|mine relaunch" "this home's low worker should move"
  assert_not_contains "$(control_calls)" "theirs" "another home's worker must never be relaunched"
  assert_grep "account=$CASE/max3" "$other/state/theirs.meta" "another home's record must be untouched"
  assert_absent "$other/state/theirs.account-floor" "another home must get no move record"
  pass "a sweep acts only on its own home's tasks"
}

test_a_malformed_list_is_reported_once_and_moves_nothing() {
  new_home malformed
  login "$CASE/max3" 5
  login "$CASE/max2" 70
  printf 'relative\n' > "$HOME_DIR/config/worker-claude-accounts"
  worker m "$CASE/max3"
  run_floor sweep
  assert_contains "$(reports)" "config/worker-claude-accounts must hold one account per line" "a malformed list should be reported"
  clear_reports
  run_floor sweep
  [ -z "$(reports)" ] || fail "the same malformed list must not be reported again: $(reports)"
  [ -z "$(control_calls)" ] || fail "a malformed list must move nothing: $(control_calls)"
  assert_absent "$CASE/quota-reads" "a malformed list must not read any quota"
  pass "a malformed list is reported once and moves nothing"
}

test_tick_is_inert_without_the_list_and_starts_one_detached_sweep() {
  local i
  new_home tick
  login "$CASE/max3" 5
  login "$CASE/max2" 70
  worker t "$CASE/max3"
  [ -z "$(run_floor tick)" ] || fail "a tick without the list must print nothing"
  assert_absent "$HOME_DIR/state/.worker-account-floor-last" "a tick without the list must start no sweep"
  declare_floor_list "$CASE/max2" "$CASE/max3"
  run_floor tick >/dev/null
  for i in $(seq 1 100); do
    [ -z "$(reports)" ] || break
    sleep 0.1
  done
  assert_contains "$(reports)" "moved t from $CASE/max3" "the tick should start a detached sweep that moves the worker"
  clear_reports
  worker t2 "$CASE/max3"
  run_floor tick >/dev/null
  sleep 1
  [ "$(control_calls | wc -l | tr -d ' ')" = 1 ] || fail "a tick inside the interval must not start another sweep: $(control_calls)"
  pass "the tick does nothing without the list and starts at most one detached sweep per interval"
}

test_a_worker_under_the_floor_moves_to_the_login_with_most_left
test_a_healthy_worker_and_non_candidates_are_untouched
test_no_login_clears_the_floor
test_a_busy_worker_waits_until_it_is_between_steps
test_no_double_relaunch
test_another_homes_worker_is_never_touched
test_a_malformed_list_is_reported_once_and_moves_nothing
test_tick_is_inert_without_the_list_and_starts_one_detached_sweep

echo "# all fm-worker-account-floor tests passed"
