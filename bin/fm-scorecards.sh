#!/usr/bin/env bash
# fm-scorecards.sh - publish the dated scorecard ranking that dispatch reads,
# and apply the dispatch scorecard step by hand.
#
# Usage:
#   fm-scorecards.sh publish <scores.tsv> <ranking.json>
#   fm-scorecards.sh rank --rule <n|rule_n> [<harness>:<model>[:<effort>]]...
#
# publish: reads a tab-separated scorecard file whose header row names at least
#   task_type, tool, model, and quality (any order, other columns ignored), and
#   writes the schema-1 ranking that bin/fm-scorecard-lib.sh defines to
#   <ranking.json>, atomically, stamped with the current UTC time. A row counts
#   as rated when its quality is a number from 1 through 5; tool is the
#   harness. Rows are grouped by task_type, tool, and model exactly as written,
#   with no renaming. quality_sd is the pooled within-group standard deviation
#   of the ratings, which the tie band uses. A physical line whose field count differs from the
#   header's is a malformed line: it is listed under exceptions.malformed_lines
#   by line number and counted nowhere else. Unrated rows are counted under
#   exceptions.unrated_rows. Prints one summary line. Exit 2 for an unreadable
#   input, a header missing a required column, or an unwritable output.
#
# rank: the scorecard step of the quota-array-dispatch skill, for firstmate's
#   own intake. Reads the effective home's config/crew-dispatch.json
#   (FM_CONFIG_OVERRIDE selects another config directory) for the top-level
#   `scorecards` declaration and rule <n>'s `scorecard_types`, where <n> counts
#   rules from 1 as the typed resolver's rule_<n> does. Pass every candidate
#   that has already passed the eligibility, reasoning-class, and runway gates
#   and the preferred-provider restriction, and only those. Prints:
#     scorecards:
#       status: decisive | tied | thin | absent | stale | off | error
#       reason: <why, for every status but decisive and tied>
#       rule / types / ranking lines when the step applies
#       candidate: <harness>:<model>[:<effort>] rated=<n> mean=<m|-> -> scored | too thin
#       choose: <candidate>            (decisive: dispatch it)
#       rank_among: <candidate> ...    (tied: spendPriority decides among these only)
#   thin, absent, and stale leave spendPriority to rank every passed candidate
#   as before; off means the rule or home does not enable the step; error means
#   the ranking is unreadable or malformed, which is reported, never ranked
#   around. Exit 0 for every status; exit 2 for a usage error, an absent or
#   malformed crew-dispatch.json, or a rule number outside the file.
#
# Owners: bin/fm-scorecard-lib.sh owns the ranking format, evidence join,
#   decision, and the numbers' basis; docs/configuration.md "Crew dispatch
#   profiles" owns the declarations.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-scorecard-lib.sh
. "$SCRIPT_DIR/fm-scorecard-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 2; }
usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

publish() {
  local scores=$1 out=$2 tmp rows
  [ -f "$scores" ] && [ -r "$scores" ] || die "scores file not readable: $scores"
  command -v jq >/dev/null 2>&1 || die "jq required"
  rows=$(awk -F'\t' '
    NR == 1 {
      width = NF
      for (i = 1; i <= NF; i++) col[$i] = i
      split("task_type tool model quality", need, " ")
      for (k = 1; k <= 4; k++) if (!(need[k] in col)) { print "missing\t" need[k]; bad = 1 }
      if (bad) exit
      next
    }
    NF != width { print "malformed\t" NR; next }
    {
      q = $(col["quality"])
      if (q ~ /^[0-9]+(\.[0-9]+)?$/ && q + 0 >= 1 && q + 0 <= 5)
        print "rated\t" $(col["task_type"]) "\t" $(col["tool"]) "\t" $(col["model"]) "\t" q
      else print "unrated"
    }' "$scores") || die "could not read scores file: $scores"
  if printf '%s\n' "$rows" | grep -q '^missing	'; then
    die "scores header lacks: $(printf '%s\n' "$rows" | sed -n 's/^missing	//p' | paste -sd, -)"
  fi
  tmp="$out.tmp.$$"
  if ! printf '%s\n' "$rows" | jq -R -s --arg source "$scores" '
      split("\n") | map(select(length > 0) | split("\t")) as $rows |
      ([$rows[] | select(.[0] == "rated")] | group_by([.[1], .[2], .[3]])
        | map(map(.[4] | tonumber))) as $groups |
      ([$groups[] | (add / length) as $m | map((. - $m) * (. - $m)) | add] | add // 0) as $ss |
      ([$groups[] | length - 1] | add // 0) as $dof |
      {
        schema: 1,
        published_at: (now | floor | todateiso8601),
        source: $source,
        quality_sd: (if $dof > 0 then ($ss / $dof | sqrt) else null end),
        groups: ([$rows[] | select(.[0] == "rated")]
          | group_by([.[1], .[2], .[3]])
          | map({task_type: .[0][1], harness: .[0][2], model: .[0][3],
                 rated: length, quality_sum: (map(.[4] | tonumber) | add)})),
        exceptions: {
          unrated_rows: ([$rows[] | select(.[0] == "unrated")] | length),
          malformed_lines: [$rows[] | select(.[0] == "malformed") | .[1] | tonumber]
        }
      }' > "$tmp" 2>/dev/null || ! mv -f -- "$tmp" "$out"; then
    rm -f -- "$tmp"
    die "could not write ranking: $out"
  fi
  jq -r '"published \(input_filename): \(.groups | length) groups, \([.groups[].rated] | add // 0) rated tasks, \(.exceptions.unrated_rows) unrated rows, malformed lines: \(if (.exceptions.malformed_lines | length) == 0 then "none" else (.exceptions.malformed_lines | map(tostring) | join(",")) end)"' "$out"
}

rank() {
  local rule='' n file problem types state
  local -a cands=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --rule) [ $# -ge 2 ] || die "--rule needs a value"; rule=$2; shift 2 ;;
      -*) die "unknown flag $1" ;;
      *) cands+=("$1"); shift ;;
    esac
  done
  [ -n "$rule" ] || die "--rule required (see --help)"
  n=${rule#rule_}
  case "$n" in ''|0*|*[!0-9]*) die "--rule must be a rule number from 1, or rule_<n>" ;; esac
  command -v jq >/dev/null 2>&1 || die "jq required"
  file="$CONFIG/crew-dispatch.json"
  [ -f "$file" ] && [ -r "$file" ] || die "crew dispatch rules not readable: $file"
  problem=$(jq -r "$FM_SCORECARD_JQ"'
    if type != "object" then "top-level value must be an object"
    elif has("rules") and (.rules | type) != "array" then "rules must be an array"
    else (sc_config_problem // empty) end' "$file" 2>/dev/null) || die "malformed crew dispatch rules: $file (not JSON)"
  [ -z "$problem" ] || die "malformed crew dispatch rules: $file - $problem"
  jq -e --argjson n "$n" '(.rules // []) | length >= $n' "$file" >/dev/null || die "rule_$n is not in $file"
  types=$(jq -c --argjson n "$n" '.rules[$n - 1] | if type == "object" then .scorecard_types // null else null end' "$file")
  if [ "$types" = null ] || ! jq -e 'has("scorecards")' "$file" >/dev/null; then
    printf 'scorecards:\n  status: off\n  reason: rule_%s or this home does not enable scorecards; spendPriority ranks as before\n' "$n"
    return 0
  fi
  state=$(fm_scorecard_load "$(fm_scorecard_path "$(jq -r '.scorecards.ranking' "$file")")")
  printf '%s\n' "${cands[@]+"${cands[@]}"}" | jq -R -s -r --argjson state "$state" --argjson types "$types" \
    --arg rule "rule_$n" --argjson sc_min "$FM_SCORECARD_MIN_RATED" "$FM_SCORECARD_JQ"'
    def flat: tostring | gsub("[\t\r\n]"; " ");
    (split("\n") | map(select(length > 0))) as $keys |
    ($keys | map(. as $k | split(":") as $p | {key: $k, harness: $p[0], model: ($p[1] // "")})) as $c |
    "scorecards:",
    if $state.state != "ok" then
      "  status: \(if $state.state == "invalid" then "error" else $state.state end)",
      "  reason: \($state.reason | flat)\(if $state.state == "invalid" then "; report it, do not rank around it" else "; spendPriority ranks as before" end)"
    else
      ([$c[] | {key, label: .key} + sc_evidence($state.ranking; $types; .harness; .model)]) as $evi |
      sc_decide($evi; $sc_min; $state.ranking.quality_sd) as $d |
      "  status: \($d.verdict)",
      (if $d.verdict == "thin" then "  reason: \($d.scored) candidate(s) with \($sc_min)+ rated tasks; spendPriority ranks every passed candidate as before" else empty end),
      "  rule: \($rule)   types: \($types | join(",") | flat)",
      "  ranking: \($state.path | flat) published \($state.ranking.published_at)",
      ($evi[] | "  candidate: \(.label | flat) rated=\(.rated) mean=\(if .mean == null then "-" else (.mean | sc_round) end) -> \(if .rated >= $sc_min then "scored" else "too thin" end)"),
      (if $d.verdict == "decisive" then
         "  choose: \($d.leader.label | flat)   lead \($d.runner.gap | sc_round) over \($d.runner.label | flat) exceeds the tie band \($d.runner.band | sc_round)"
       elif $d.verdict == "tied" then "  rank_among: \($d.tied | map(flat) | join(" "))"
       else empty end)
    end'
}

case "${1:-}" in
  publish) shift; [ $# -eq 2 ] || die "publish needs <scores.tsv> <ranking.json>"; publish "$1" "$2" ;;
  rank) shift; rank "$@" ;;
  -h|--help) usage ;;
  '') die "subcommand required (see --help)" ;;
  *) die "unknown subcommand $1" ;;
esac
