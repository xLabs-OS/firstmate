#!/usr/bin/env bash
# tests/fm-secondmate-charter-status.test.sh - the shared integration fixture
# for a second mate's two-half charter and its status in the mates list:
#
#   launch (composed charter) -> route -> pause -> end -> offboard
#
# Coverage anchored here (must not regress):
#   - a job-half charter launches from state/charter-launch.md, composed from
#     its job text byte for byte plus the current shared operating text, the
#     main home's config/secondmate-include.md, and the mate home's own
#     data/lead-standing-lines.md
#   - a legacy single-file charter still launches with every byte intact
#   - a remote mate's composition names its own relay log and inbox
#   - a missing or invalid part stops the launch before any endpoint exists,
#     and a stale earlier composition is never reused
#   - a legacy mates-list entry reads as active; set writes one atomic entry
#     and renders field 8 of the job half
#   - a paused or ended mate refuses new backlog work, while steering,
#     relaunch, and retirement (offboarding) stay available
#   - a half-applied transition reads as paused, is reported, and blocks
#     new work
set -u

# shellcheck source=tests/secondmate-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/secondmate-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-secondmate-charter-status)
export FM_BACKEND=tmux

HOME_DIR="$TMP_ROOT/main home"
SUB="$TMP_ROOT/lead-home"
SUB_ABS=
FAKEBIN=
LOG="$TMP_ROOT/tmux.log"
PANE="$TMP_ROOT/pane.txt"
JOB_TEXT="$TMP_ROOT/job-text.md"

run_main() {  # run a firstmate command against the main home with the fakes
  PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" FM_FAKE_TMUX_LOG="$LOG" FM_FAKE_TMUX_CAPTURE="$PANE" "$@"
}

# The job text between the composed charter's role line and its first shared
# heading, which must equal the job half after its marker line.
composed_job_text() {  # <composed charter>
  awk '
    NR == 1 { next }
    NR == 2 && $0 == "" { next }
    $0 == "# Operating model" { exit }
    { print }
  ' "$1" | sed '$ { /^$/ d; }'
}

setup_world() {
  mkdir -p "$HOME_DIR/projects" "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config"
  fm_git_init_commit "$HOME_DIR/projects/alpha"
  fm_git_add_origin "$HOME_DIR/projects/alpha" "$TMP_ROOT/remotes/alpha.git"
  printf '%s\n' '- alpha [direct-PR] - alpha project (added 2026-06-22)' > "$HOME_DIR/data/projects.md"
  FAKEBIN=$(make_fake_tmux "$TMP_ROOT/fake")
  scaffold_secondmate_charter "$HOME_DIR" lead 'Own the widget storefront for the main firstmate.' alpha \
    || fail "job-half scaffold failed"
  # A custom job: a numbered status field and a dated amendment whose text
  # carries shell-significant characters, kept byte for byte.
  cat >> "$HOME_DIR/data/lead/brief.md" <<'EOF'

## 8. Status
Active (since 2026-10-04, from the mates list).

## Amendment, Nov 2 2026: full read access
- Captain, ~8:10 AM PST: "full access, no more limitations" - keep `$HOME`, $(not run), and \backslashes\ as written.
- Sending and deleting keep needing an explicit OK per item.
EOF
  tail -n +2 "$HOME_DIR/data/lead/brief.md" > "$JOB_TEXT"
  printf '%s\n' '- A live change is accepted only with a dry run, exact counts, and a read-back.' \
    > "$HOME_DIR/config/secondmate-include.md"
}

phase_seed() {
  run_main "$ROOT/bin/fm-home-seed.sh" lead "$SUB" alpha >/dev/null || fail "seed failed"
  SUB_ABS=$(cd "$SUB" && pwd -P)
  assert_grep 'FIRSTMATE_CHARTER: job-half v1' "$SUB/data/charter.md" "the seeded charter is not a job half"
  assert_no_grep '# Operating model' "$SUB/data/charter.md" "the seeded job half froze a copy of the shared text"
  assert_grep "added $(date +%F); status: active since $(date +%F))" "$HOME_DIR/data/secondmates.md" \
    "a new mates-list entry did not start active and dated"
  assert_grep "Active (since $(date +%F), from the mates list)." "$SUB/data/charter.md" \
    "seeding did not render the new status into the job half"
  # Seeding renders only the status line; every other job byte is as authored.
  diff <(tail -n +2 "$SUB/data/charter.md") "$JOB_TEXT" | grep '^[<>]' | grep -v 'since 20' \
    && fail "seeding changed job text outside the status field"
  tail -n +2 "$SUB/data/charter.md" > "$JOB_TEXT"
  printf '%s\n' '# Lead standing lines' '- Read the client file at the start of every task.' \
    > "$SUB/data/lead-standing-lines.md"
  pass "seed: the charter is a job half and the new entry starts active"
}

phase_launch() {
  local composed="$SUB/state/charter-launch.md" body
  : > "$LOG"
  run_main "$ROOT/bin/fm-spawn.sh" lead "$SUB" codex --secondmate >/dev/null || fail "job-half launch failed"
  assert_grep "$SUB_ABS/state/charter-launch.md" "$LOG" "the launch did not use the composed charter"
  assert_no_grep "$SUB_ABS/data/charter.md" "$LOG" "the launch used the bare job half"
  [ "$(head -n 1 "$composed")" = "You are a persistent second mate managed by the main firstmate. Work on your own; do not wait for a human." ] \
    || fail "the composed charter does not open with the role line"
  body=$(composed_job_text "$composed")
  [ "$body" = "$(cat "$JOB_TEXT")" ] || fail "the composed charter changed the custom job text"
  assert_grep "appended to '$HOME_DIR/state/lead.status'" "$composed" "the composed charter did not name the parent channel"
  assert_grep "$HOME_DIR/state/lead.inbox" "$composed" "the composed charter did not name the steering inbox"
  assert_grep '# Status in the mates list' "$composed" "the composed charter lost the status rule"
  assert_grep '# Definition of done' "$composed" "the composed charter lost the definition of done"
  assert_grep '# Home lead additions' "$composed" "the composed charter dropped the home include"
  assert_grep 'exact counts, and a read-back' "$composed" "the composed charter changed the home include text"
  assert_grep "# This home's lead standing lines" "$composed" "the composed charter dropped the standing lines"
  assert_grep 'Read the client file at the start of every task.' "$composed" "the composed charter changed the standing lines"
  pass "launch: a job half launches from a fresh composition that keeps its job text byte for byte"
}

phase_launch_refusals() {
  local out rc root entry
  run_main tmux kill-window -t firstmate:fm-lead >/dev/null 2>&1 || true
  rm -f "$HOME_DIR/state/lead.meta"
  cp "$SUB/data/charter.md" "$TMP_ROOT/charter.good"

  printf '%s\n' 'stale composition' > "$SUB/state/charter-launch.md"
  printf '\n# Operating model\nA frozen copy.\n' >> "$SUB/data/charter.md"
  out=$(run_main "$ROOT/bin/fm-spawn.sh" lead "$SUB" codex --secondmate 2>&1); rc=$?
  expect_code 1 "$rc" "a job half carrying a shared section must stop the launch"
  assert_contains "$out" "carries the shared section '# Operating model'" "the refusal did not name the duplicated section"
  assert_absent "$SUB/state/charter-launch.md" "a refused launch left a stale composition to reuse"
  assert_absent "$HOME_DIR/state/lead.meta" "a refused launch recorded an endpoint"
  cp "$TMP_ROOT/charter.good" "$SUB/data/charter.md"

  mkdir "$SUB/data/lead-standing-lines.md.d"
  mv "$SUB/data/lead-standing-lines.md" "$TMP_ROOT/standing.good"
  mv "$SUB/data/lead-standing-lines.md.d" "$SUB/data/lead-standing-lines.md"
  out=$(run_main "$ROOT/bin/fm-spawn.sh" lead "$SUB" codex --secondmate 2>&1); rc=$?
  expect_code 1 "$rc" "an unreadable standing-lines file must stop the launch"
  assert_contains "$out" "lead-standing-lines.md must be a readable regular file" "the refusal did not name the standing lines"
  rmdir "$SUB/data/lead-standing-lines.md"
  mv "$TMP_ROOT/standing.good" "$SUB/data/lead-standing-lines.md"

  # The shared operating text has one owner, bin/fm-brief.sh; a code root
  # without it cannot compose, so the launch stops instead of guessing.
  root="$TMP_ROOT/root-without-shared"
  mkdir -p "$root/bin"
  for entry in "$ROOT/bin"/*; do
    [ "$(basename "$entry")" = fm-brief.sh ] || ln -s "$entry" "$root/bin/$(basename "$entry")"
  done
  out=$(run_main env FM_ROOT_OVERRIDE="$root" FM_SKIP_SECONDMATE_SYNC=1 FM_SKIP_SECONDMATE_INHERIT=1 \
    "$ROOT/bin/fm-spawn.sh" lead "$SUB" codex --secondmate 2>&1); rc=$?
  expect_code 1 "$rc" "a missing shared operating source must stop the launch"
  assert_contains "$out" "its charter could not be composed" "the refusal did not say the charter could not be composed"
  assert_absent "$HOME_DIR/state/lead.meta" "a launch without the shared text recorded an endpoint"
  pass "launch: a missing or invalid part stops the launch and never reuses a stale composition"
}

phase_route_active() {
  local out
  if ! command -v tasks-axi >/dev/null 2>&1; then
    echo "skip: tasks-axi not found (backlog handoff delegates to it)"
    return 0
  fi
  run_main "$ROOT/bin/fm-spawn.sh" lead "$SUB" codex --secondmate >/dev/null || fail "relaunch for routing failed"
  cat > "$HOME_DIR/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] feat-a - first routed item (repo: alpha)
- [ ] feat-b - second routed item (repo: alpha)
- [ ] feat-c - third routed item (repo: alpha)

## Done
EOF
  out=$(run_main "$ROOT/bin/fm-backlog-handoff.sh" lead feat-a 2>&1) || fail "an active mate refused new work: $out"
  assert_grep 'feat-a' "$SUB/data/backlog.md" "the active mate did not receive the routed item"
  pass "route: an active mate takes new work"
}

phase_pause() {
  local out rc
  out=$(run_main "$ROOT/bin/fm-secondmate-status.sh" set lead paused --since 2026-11-22) || fail "pausing the mate failed"
  assert_contains "$out" "effective=paused" "the paused mate did not read as paused"
  assert_grep 'status: paused since 2026-11-22)' "$HOME_DIR/data/secondmates.md" "the mates list did not record the pause"
  [ "$(grep -c '^- lead ' "$HOME_DIR/data/secondmates.md")" -eq 1 ] || fail "the pause duplicated the entry"
  assert_grep 'Paused (since 2026-11-22, from the mates list).' "$SUB/data/charter.md" "field 8 did not render the pause"
  # Only field 8 changed in the job half.
  diff <(tail -n +2 "$SUB/data/charter.md") "$JOB_TEXT" | grep '^[<>]' | grep -v 'since 20' \
    && fail "pausing changed job text outside the status field"
  if command -v tasks-axi >/dev/null 2>&1; then
    out=$(run_main "$ROOT/bin/fm-backlog-handoff.sh" lead feat-b 2>&1); rc=$?
    expect_code 1 "$rc" "a paused mate must refuse new work"
    assert_contains "$out" "is paused since 2026-11-22" "the refusal did not name the pause"
    assert_grep 'feat-b' "$HOME_DIR/data/backlog.md" "a refused handoff moved the item anyway"
  fi
  # Offboarding stays open: a steer still reaches the paused mate.
  printf '❯\n' > "$PANE"
  run_main env FM_FAKE_TMUX_WINDOW="firstmate:fm-lead" \
    "$ROOT/bin/fm-send.sh" fm-lead 'Offboard: hand your open items back.' >/dev/null 2>&1 \
    || fail "an offboarding steer to a paused mate was refused"
  assert_present "$HOME_DIR/state/lead.inbox/001.msg" "the offboarding steer did not reach the paused mate"
  out=$(run_main "$ROOT/bin/fm-secondmate-status.sh" list --attention)
  assert_contains "$out" 'lead paused since 2026-11-22' "the attention list did not name the paused mate"
  pass "pause: one atomic entry, field 8 rendered, new work refused, offboarding steer delivered, attention list names it"
}

phase_half_applied() {
  local out rc
  # A transition that wrote the mates list but not the charter render.
  sed -i.bak 's/status: paused since 2026-11-22)/status: active since 2026-11-23)/' "$HOME_DIR/data/secondmates.md"
  rm -f "$HOME_DIR/data/secondmates.md.bak"
  out=$(run_main "$ROOT/bin/fm-secondmate-status.sh" get lead) || fail "status get failed on a half-applied transition"
  assert_contains "$out" "effective=paused" "a half-applied transition read as active"
  assert_contains "$out" "mismatch=1" "a half-applied transition was not reported"
  out=$(run_main "$ROOT/bin/fm-secondmate-status.sh" list --attention)
  assert_contains "$out" 'treated as paused' "the attention list did not report the mismatch"
  if command -v tasks-axi >/dev/null 2>&1; then
    out=$(run_main "$ROOT/bin/fm-backlog-handoff.sh" lead feat-b 2>&1); rc=$?
    expect_code 1 "$rc" "a half-applied transition must block new work"
    assert_contains "$out" "renders paused since 2026-11-22" "the refusal did not name the disagreement"
  fi
  run_main "$ROOT/bin/fm-secondmate-status.sh" set lead active --since 2026-11-23 >/dev/null || fail "completing the transition failed"
  out=$(run_main "$ROOT/bin/fm-secondmate-status.sh" get lead)
  assert_contains "$out" "effective=active" "the completed transition did not read as active"
  assert_contains "$out" "mismatch=0" "the completed transition still reported a mismatch"
  pass "half-applied: a disagreement reads as paused, is reported, blocks new work, and the rerun converges"
}

phase_end_and_offboard() {
  local out rc
  run_main "$ROOT/bin/fm-secondmate-status.sh" set lead ended --since 2026-11-24 >/dev/null || fail "ending the mate failed"
  if command -v tasks-axi >/dev/null 2>&1; then
    out=$(run_main "$ROOT/bin/fm-backlog-handoff.sh" lead feat-c 2>&1); rc=$?
    expect_code 1 "$rc" "an ended mate must refuse new work"
    assert_contains "$out" "is ended since 2026-11-24" "the refusal did not name the end"
  fi
  # The ended mate can still be relaunched to finish offboarding.
  run_main tmux kill-window -t firstmate:fm-lead >/dev/null 2>&1 || true
  rm -f "$HOME_DIR/state/lead.meta"
  run_main "$ROOT/bin/fm-spawn.sh" lead "$SUB" codex --secondmate >/dev/null 2>&1 || fail "an ended mate could not relaunch to offboard"
  assert_grep 'Ended (since 2026-11-24, from the mates list).' "$SUB/state/charter-launch.md" \
    "the relaunch did not carry the ended status"
  # Retirement completes the offboarding.
  FM_HOME="$HOME_DIR" bash -c '
    . "$1"
    for rec in "$2/state/pending-replies"/*; do
      [ -f "$rec" ] || continue
      fm_pending_reply_set "$rec" phase resolved
      fm_pending_reply_set "$rec" delivered_epoch 1
    done
  ' _ "$ROOT/bin/fm-pending-reply-lib.sh" "$HOME_DIR" || fail "could not settle pending replies"
  [ ! -f "$SUB/data/backlog.md" ] || : > "$SUB/data/backlog.md"
  out=$(run_main "$ROOT/bin/fm-teardown.sh" lead 2>&1) || fail "retiring the ended mate failed: $out"
  assert_no_grep '- lead ' "$HOME_DIR/data/secondmates.md" "retirement left the ended mate's entry"
  pass "end: new work refused, relaunch and retirement complete the offboarding"
}

test_legacy_charter_launches_unchanged() {
  local home="$TMP_ROOT/legacy main" sub="$TMP_ROOT/legacy-home" composed legacy
  mkdir -p "$home/data" "$home/state" "$home/projects"
  fm_git_init_commit "$home/projects/alpha"
  fm_git_add_origin "$home/projects/alpha" "$TMP_ROOT/remotes/legacy-alpha.git"
  printf '%s\n' '- alpha [direct-PR] - alpha project (added 2026-06-22)' > "$home/data/projects.md"
  FM_HOME="$home" FM_SECONDMATE_CHARTER='Legacy domain.' "$ROOT/bin/fm-brief.sh" old --secondmate alpha >/dev/null \
    || fail "legacy fixture scaffold failed"
  # A pre-split charter: the full text in one file, with a custom amendment.
  legacy="$home/data/old/brief.md"
  { printf '%s\n\n' 'You are a persistent second mate managed by the main firstmate. Work on your own; do not wait for a human.'
    tail -n +2 "$legacy"
    printf '\n# Operating model\nLegacy frozen operating text.\n\n## Amendment\n- keep me\n'
  } > "$legacy.full"
  mv "$legacy.full" "$legacy"
  PATH="$FAKEBIN:$PATH" FM_HOME="$home" "$ROOT/bin/fm-home-seed.sh" old "$sub" alpha >/dev/null || fail "legacy seed failed"
  # A legacy entry without a status field reads as active.
  sed -i.bak 's/; status: active since [0-9-]*)/)/' "$home/data/secondmates.md"
  rm -f "$home/data/secondmates.md.bak"
  [ "$(FM_HOME="$home" "$ROOT/bin/fm-secondmate-status.sh" get old | sed -n 's/^effective=//p')" = active ] \
    || fail "a legacy entry without a status did not read as active"
  : > "$LOG"
  PATH="$FAKEBIN:$PATH" FM_HOME="$home" FM_FAKE_TMUX_LOG="$LOG" FM_FAKE_TMUX_CAPTURE="$PANE" \
    "$ROOT/bin/fm-spawn.sh" old "$sub" codex --secondmate >/dev/null || fail "legacy launch failed"
  composed="$sub/state/charter-launch.md"
  cmp -s "$sub/data/charter.md" "$composed" || fail "a legacy charter launched with changed bytes"
  pass "legacy: a single-file charter launches byte for byte and a status-less entry reads as active"
}

test_remote_leg_composes_its_own_channel() {
  local home="$TMP_ROOT/remote-home" composed out
  mkdir -p "$home/data" "$home/state/parent-route" "$home/data/.parent-route" "$home/config"
  make_firstmate_git_root "$home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=fixture-host\n' > "$home/.fm-secondmate-parent"
  printf '%s\n' far > "$home/.fm-secondmate-home"
  printf '%s\n' "FIRSTMATE_CHARTER: job-half v1" '# Charter' 'Remote domain.' > "$home/data/charter.md"
  : > "$LOG"
  mkdir -p "$TMP_ROOT/remote-code-home"
  out=$(PATH="$FAKEBIN:$PATH" FM_HOME="$TMP_ROOT/remote-code-home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$home/state/parent-route" FM_DATA_OVERRIDE="$home/data/.parent-route" \
    FM_CONFIG_OVERRIDE="$home/config" FM_SKIP_SECONDMATE_INHERIT=1 FM_SKIP_SECONDMATE_SYNC=1 \
    FM_FAKE_TMUX_LOG="$LOG" FM_FAKE_TMUX_CAPTURE="$PANE" \
    "$ROOT/bin/fm-spawn.sh" far "$home" codex --secondmate 2>&1) || fail "remote-leg launch failed: $out"
  composed="$home/state/charter-launch.md"
  assert_grep "appended to '$home/state/parent-replies.status'" "$composed" \
    "the remote composition did not name the mate's own relay log"
  assert_grep "$home/state/parent-route/far.inbox" "$composed" "the remote composition did not name its host-local inbox"
  assert_no_grep 'fm-fleet-ledger.sh' "$composed" "the remote composition kept the parent's fleet-ledger step"
  assert_grep 'Remote domain.' "$composed" "the remote composition lost its job text"
  pass "remote: the host-local launch composes the mate's own relay log and inbox"
}

test_remote_rows_read_status() {
  local home="$TMP_ROOT/remote-rows" out
  mkdir -p "$home/data/far" "$home/state"
  printf -- '- far - Remote domain. (host: build-mac; root: /srv/fm-root; home: /srv/fm-home; scope: remote work; projects: alpha; added 2026-10-02)\n' \
    > "$home/data/secondmates.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-secondmate-status.sh" get far) || fail "a legacy remote row did not read"
  assert_contains "$out" "effective=active" "a legacy remote row without a status did not read as active"
  printf '%s\n' 'FIRSTMATE_CHARTER: job-half v1' '# Far' '## 8. Status' 'Active (since 2026-10-02, from the mates list).' \
    > "$home/data/far/brief.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-secondmate-status.sh" set far paused --since 2026-11-22) || fail "pausing a remote row failed"
  assert_grep 'added 2026-10-02; status: paused since 2026-11-22)' "$home/data/secondmates.md" "the remote row did not record the pause"
  assert_grep 'Paused (since 2026-11-22, from the mates list).' "$home/data/far/brief.md" \
    "the remote charter source did not render the pause"
  assert_contains "$out" "provisioned again" "the remote pause did not say when the host copy changes"
  printf -- '- bad - Bad. (home: /tmp/bad; scope: x; projects: a; added 2026-10-02; status: retired since 2026-11-22)\n' \
    >> "$home/data/secondmates.md"
  if FM_HOME="$home" "$ROOT/bin/fm-secondmate-status.sh" list >/dev/null 2>&1; then
    fail "an unknown status word was accepted"
  fi
  pass "remote rows: a legacy row reads as active, a pause renders into its charter source, an unknown status is malformed"
}

setup_world
phase_seed
phase_launch
phase_launch_refusals
phase_route_active
phase_pause
phase_half_applied
phase_end_and_offboard
test_legacy_charter_launches_unchanged
test_remote_leg_composes_its_own_channel
test_remote_rows_read_status
