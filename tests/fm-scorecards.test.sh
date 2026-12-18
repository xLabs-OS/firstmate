#!/usr/bin/env bash
# Behavior tests for bin/fm-scorecards.sh: publishing the dated scorecard
# ranking from a scorecard file, and the hand intake's scorecard step that
# reads it. Every case runs offline against fixtures in a temporary home.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TOOL="$ROOT/bin/fm-scorecards.sh"
TMP_ROOT=$(fm_test_tmproot fm-scorecards)
HOME_DIR="$TMP_ROOT/home"
CONFIG_DIR="$HOME_DIR/config"
RANKING="$HOME_DIR/data/ranking.json"
mkdir -p "$CONFIG_DIR" "$HOME_DIR/data"

run() {  # <exit-var> <out-var> <err-var> [args...]
  local __exit=$1 __out=$2 __err=$3 _out _code
  shift 3
  _out=$(FM_HOME="$HOME_DIR" "$TOOL" "$@" 2> "$TMP_ROOT/stderr")
  _code=$?
  printf -v "$__exit" '%s' "$_code"
  printf -v "$__out" '%s' "$_out"
  printf -v "$__err" '%s' "$(cat "$TMP_ROOT/stderr")"
}
code='' out='' err=''

write_config() {  # [extra jq filter]
  jq -n '{
    scorecards: {ranking: "data/ranking.json"},
    rules: [
      {when: "Simple fixes.", scorecard_types: ["simple-fix", "bug-fix"],
       use: [{harness: "claude", model: "sonnet"}, {harness: "cursor", model: "grok"}]},
      {when: "Everything else.", use: {harness: "claude", model: "opus"}}
    ]}' | jq "${1:-.}" > "$CONFIG_DIR/crew-dispatch.json"
}
write_ranking() {  # <published_at> <groups JSON>
  jq -n --arg at "$1" --argjson groups "$2" \
    '{schema: 1, published_at: $at, source: "fixture", quality_sd: 0.6, groups: $groups}' > "$RANKING"
}
now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
groups() {  # <claude sonnet rated> <sum> <cursor grok rated> <sum>
  jq -cn --argjson a "$1" --argjson b "$2" --argjson c "$3" --argjson d "$4" '[
    {task_type: "simple-fix", harness: "claude", model: "sonnet", rated: $a, quality_sum: $b},
    {task_type: "simple-fix", harness: "cursor", model: "grok", rated: $c, quality_sum: $d},
    {task_type: "simple-fix", harness: "codex", model: "sol", rated: 40, quality_sum: 200}]'
}

test_publish() {
  local scores="$TMP_ROOT/scores.tsv"
  printf '%s\n' \
    $'date_pt\ttask_type\ttool\tmodel\tquality\tnote' \
    $'d\tsimple-fix\tclaude\tsonnet\t5\ta' \
    $'d\tsimple-fix\tclaude\tsonnet\t4\tb' \
    $'d\tsimple-fix\tclaude\tsonnet\t3\tc' \
    $'d\tsimple-fix\tcursor\tgrok\t5\td' \
    $'d\tsimple-fix\tcursor\tgrok\t-\te' \
    $'d\tbad-line\tclaude' \
    $'d\tsimple-fix\tcursor\tgrok\t7\tf' \
    $'d\tfeature-build\tclaude\tsonnet\t4.5\tg' > "$scores"
  run code out err publish "$scores" "$RANKING"
  expect_code 0 "$code" "publish exits 0"
  assert_contains "$out" "published $RANKING: 3 groups, 5 rated tasks, 2 unrated rows, malformed lines: 7" "publish summary"
  assert_equals '[{"task_type":"feature-build","harness":"claude","model":"sonnet","rated":1,"quality_sum":4.5},{"task_type":"simple-fix","harness":"claude","model":"sonnet","rated":3,"quality_sum":12},{"task_type":"simple-fix","harness":"cursor","model":"grok","rated":1,"quality_sum":5}]' \
    "$(jq -c '.groups' "$RANKING")" "groups are exact task type, harness, and model sums"
  assert_equals '{"unrated_rows":2,"malformed_lines":[7]}' "$(jq -c '.exceptions' "$RANKING")" "exceptions list unrated rows and the malformed line"
  assert_equals 1 "$(jq '.quality_sd' "$RANKING")" "quality_sd is the pooled within-group deviation"
  jq -e '.schema == 1 and (.published_at | fromdateiso8601 | . <= now and . > now - 600)' "$RANKING" >/dev/null ||
    fail "publish stamps schema 1 and the current UTC time"
  printf '%s\n' $'task_type\ttool\tmodel' $'simple-fix\tclaude\tsonnet' > "$TMP_ROOT/no-quality.tsv"
  run code out err publish "$TMP_ROOT/no-quality.tsv" "$TMP_ROOT/never.json"
  expect_code 2 "$code" "a header without quality is refused"
  assert_contains "$err" 'scores header lacks: quality' "the refusal names the missing column"
  assert_absent "$TMP_ROOT/never.json" "nothing is written for a refused header"
  pass "publish: groups rated rows exactly, measures the spread, and lists exceptions"
}

test_rank_publish_round_trip() {
  local scores="$TMP_ROOT/round.tsv" i
  write_config
  printf '%s\n' $'task_type\ttool\tmodel\tquality' > "$scores"
  for i in 1 2 3 4 5 6; do printf 'simple-fix\tclaude\tsonnet\t5\nbug-fix\tcursor\tgrok\t3\n' >> "$scores"; done
  printf 'simple-fix\tclaude\tsonnet\t4\nbug-fix\tcursor\tgrok\t4\n' >> "$scores"
  run code out err publish "$scores" "$RANKING"
  expect_code 0 "$code" "round-trip publish"
  run code out err rank --rule 1 claude:sonnet cursor:grok
  expect_code 0 "$code" "round-trip rank"
  assert_contains "$out" '  status: decisive' "a published ranking decides"
  assert_contains "$out" '  candidate: cursor:grok rated=7 mean=3.14 -> scored' "evidence sums across the rule's task types"
  assert_contains "$out" '  choose: claude:sonnet' "the best scorer is chosen"
  pass "rank: reads what publish wrote and decides"
}

test_rank_statuses() {
  write_config
  write_ranking "$(now_utc)" "$(groups 10 48 10 35)"
  run code out err rank --rule rule_1 claude:sonnet cursor:grok
  expect_code 0 "$code" "decisive exits 0"
  assert_contains "$out" '  status: decisive' "decisive status"
  assert_contains "$out" '  choose: claude:sonnet   lead 1.3 over cursor:grok exceeds the tie band 0.27' "decisive explains the lead"
  assert_not_contains "$out" 'codex:sol' "a model the caller did not pass is never considered"

  write_ranking "$(now_utc)" "$(groups 10 40 10 41)"
  run code out err rank --rule 1 claude:sonnet cursor:grok
  assert_contains "$out" '  status: tied' "tied status"
  assert_contains "$out" '  rank_among: claude:sonnet cursor:grok' "tied lists the candidates spendPriority ranks among"

  write_ranking "$(now_utc)" "$(groups 4 20 10 35)"
  run code out err rank --rule 1 claude:sonnet cursor:grok
  assert_contains "$out" '  status: thin' "thin status"
  assert_contains "$out" '  candidate: claude:sonnet rated=4 mean=5 -> too thin' "thin candidate is marked"
  assert_not_contains "$out" 'choose:' "thin chooses nothing"

  run code out err rank --rule 2 claude:opus
  assert_contains "$out" '  status: off' "a rule without scorecard_types is off"

  write_ranking "$(jq -rn '(now - 20 * 86400) | floor | todateiso8601')" "$(groups 10 48 10 35)"
  run code out err rank --rule 1 claude:sonnet cursor:grok
  assert_contains "$out" '  status: stale' "stale status"

  rm -f "$RANKING"
  run code out err rank --rule 1 claude:sonnet cursor:grok
  assert_contains "$out" '  status: absent' "absent status"

  printf '{"schema": 2}\n' > "$RANKING"
  run code out err rank --rule 1 claude:sonnet cursor:grok
  expect_code 0 "$code" "a malformed ranking still exits 0"
  assert_contains "$out" '  status: error' "malformed ranking is an error"
  assert_contains "$out" 'schema must be 1; report it, do not rank around it' "the error says not to rank around it"
  pass "rank: decisive, tied, thin, off, stale, absent, and error"
}

test_rank_refusals() {
  write_config
  run code out err rank --rule 3 claude:sonnet
  expect_code 2 "$code" "a rule outside the file is refused"
  run code out err rank claude:sonnet
  expect_code 2 "$code" "rank needs --rule"
  write_config 'del(.scorecards)'
  run code out err rank --rule 1 claude:sonnet
  expect_code 2 "$code" "scorecard_types without the home declaration is refused"
  assert_contains "$err" 'scorecard_types needs the top-level scorecards declaration' "the refusal names the missing declaration"
  pass "rank: usage and declaration errors exit 2"
}

fm_test_run test_publish test_rank_publish_round_trip test_rank_statuses test_rank_refusals
