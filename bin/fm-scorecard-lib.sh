# shellcheck shell=bash
# Shared scorecard step for dispatch: reads a published, dated scorecard
# ranking and decides whether scorecard evidence picks among candidates that
# already passed every dispatch gate.
# Usage: . bin/fm-scorecard-lib.sh
#
# Consumers: bin/fm-dispatch-resolve.sh applies it in code, and
# bin/fm-scorecards.sh exposes the same step to firstmate's own intake. The
# quota-array-dispatch skill owns where the step sits in the selection
# procedure; docs/configuration.md "Crew dispatch profiles" owns the
# `scorecards` and `scorecard_types` declarations that turn it on. This file
# owns the ranking format, the evidence join, and the decision below.
#
# Ranking format (schema 1), written by `bin/fm-scorecards.sh publish`:
#   {"schema": 1, "published_at": "<YYYY-MM-DDTHH:MM:SSZ, UTC>",
#    "source": "<what it was computed from>",
#    "quality_sd": <pooled within-group standard deviation of the ratings, or
#                   null when no group has two rated tasks>,
#    "groups": [{"task_type": "<t>", "harness": "<h>", "model": "<m>",
#                "rated": <whole count of tasks with a 1-5 quality rating>,
#                "quality_sum": <sum of those ratings>}, ...]}
#   Further fields (such as the publisher's exceptions) are ignored here.
#
# Evidence: a candidate's evidence is every group whose harness and model equal
#   the candidate's exactly and whose task_type is one the matched rule declares
#   in `scorecard_types`, summed. Effort is not matched: firstmate sets effort
#   per task inside a rule, and a model id that carries its effort (a Cursor id
#   such as claude-opus-5-5-high) already separates by model.
#
# Decision, among gate-passing candidates only:
#   - A candidate with fewer than FM_SCORECARD_MIN_RATED rated tasks is too thin
#     to be compared and is left to quota ranking.
#   - With fewer than two candidates past that line, scorecards are too thin:
#     the existing ranking decides among every gate-passing candidate.
#   - Otherwise the highest mean quality leads. A candidate is tied with the
#     leader when the leader's lead over it is no more than one standard error
#     of the difference of the two means, quality_sd * sqrt(1/n1 + 1/n2).
#     A single untied leader is chosen; a tied set goes to the existing ranking,
#     which decides among the tied candidates only.
#   - A ranking older than FM_SCORECARD_MAX_AGE_DAYS, or absent, decides
#     nothing; an unreadable or malformed one is reported, never ranked around.
#
# Numbers and their basis:
#   quality_sd is measured from the published data itself at each publication:
#     sum over groups of the squared deviations from the group mean, divided by
#     the sum over groups of (rated - 1), square-rooted.
#   FM_SCORECARD_MIN_RATED=5 is an honest guess: at a spread of about 0.6
#     rating points a five-task mean has a standard error of about 0.27.
#   One standard error as the tie band is an honest guess (a convention).
#   FM_SCORECARD_MAX_AGE_DAYS=14 is an honest guess: a weekly publication plus
#     one missed week.

# shellcheck disable=SC2034 # Read by the sourcing callers.
FM_SCORECARD_MIN_RATED=5
FM_SCORECARD_MAX_AGE_DAYS=14

# jq definitions; prepend to a consumer's program.
#   sc_ranking_problem   on a ranking value: null when well formed, else a reason.
#   sc_evidence($ranking; $types; $harness; $model)
#                        {rated, mean} for one candidate (mean null when rated 0).
#   sc_decide($cands; $min; $sd)
#                        $cands: [{key, rated, mean}], $sd the ranking's
#                        quality_sd; returns
#                        {verdict: "thin", scored} |
#                        {verdict: "decisive", leader, runner} |
#                        {verdict: "tied", leader, tied: [keys]}.
#   sc_config_problem    on a crew-dispatch.json value: null when its
#                        `scorecards` and rule `scorecard_types` declarations
#                        are well formed, else a reason.
#   sc_round             a number rounded to two decimals, for display.
# shellcheck disable=SC2016,SC2034  # jq program text, not shell expansion; read by the sourcing consumers
FM_SCORECARD_JQ='
  def sc_round: (. * 100 | round) / 100;
  def sc_config_problem:
    def types_bad($t):
      ($t | type) != "array" or ($t | length) == 0
      or any($t[]; type != "string" or length == 0)
      or (($t | length) != ($t | unique | length));
    ([(.rules // []) | if type == "array" then .[] else empty end | objects]) as $rules |
    if has("scorecards") and ((.scorecards | type) != "object" or (.scorecards | keys) != ["ranking"]
        or (.scorecards.ranking | type) != "string" or (.scorecards.ranking | length) == 0)
      then "scorecards must be an object holding only a non-empty ranking path"
    elif any($rules[]; has("scorecard_types") and types_bad(.scorecard_types))
      then "scorecard_types must be a non-empty array of distinct non-empty task type names"
    elif (has("scorecards") | not) and any($rules[]; has("scorecard_types"))
      then "scorecard_types needs the top-level scorecards declaration"
    else null end;
  def sc_ranking_problem:
    if type != "object" then "top-level value must be an object"
    elif .schema != 1 then "schema must be 1"
    elif (.published_at | type) != "string" or ((.published_at | try fromdateiso8601 catch null) == null)
      then "published_at must be a UTC time such as 2026-11-23T17:00:00Z"
    elif .quality_sd != null and ((.quality_sd | type) != "number" or .quality_sd < 0)
      then "quality_sd must be a number from 0 up, or null"
    elif (.groups | type) != "array" then "groups must be an array"
    elif any(.groups[];
        type != "object"
        or (.task_type | type) != "string" or (.harness | type) != "string" or (.model | type) != "string"
        or (.rated | type) != "number" or .rated < 0 or (.rated | floor) != .rated
        or (.quality_sum | type) != "number" or .quality_sum < .rated or .quality_sum > 5 * .rated)
      then "each group needs task_type, harness, model, a whole rated count, and quality_sum from rated to 5 x rated"
    elif (.groups | map([.task_type, .harness, .model]) | (length != (unique | length)))
      then "groups must not repeat a task_type, harness, and model"
    else null end;
  def sc_evidence($ranking; $types; $harness; $model):
    ([$ranking.groups[] | select(.harness == $harness and .model == $model
        and (.task_type as $t | ($types | index($t)) != null))]) as $g |
    ($g | map(.rated) | add // 0) as $n |
    ($g | map(.quality_sum) | add // 0) as $s |
    {rated: $n, mean: (if $n > 0 then $s / $n else null end)};
  def sc_decide($cands; $min; $sd):
    ([$cands[] | select(.rated >= $min)]) as $scored |
    if ($scored | length) < 2 or $sd == null then {verdict: "thin", scored: ($scored | length)}
    else
      ($scored | max_by(.mean)) as $lead |
      ([$scored[] | . + {gap: ($lead.mean - .mean), band: ($sd * ((1 / $lead.rated) + (1 / .rated) | sqrt))}]) as $cmp |
      ([$cmp[] | select(.gap <= .band)]) as $tied |
      if ($tied | length) == 1 then
        {verdict: "decisive", leader: $lead,
         runner: ([$cmp[] | select(.key != $lead.key)] | max_by(.mean))}
      else {verdict: "tied", leader: $lead, tied: [$tied[].key]} end
    end;
'

# fm_scorecard_path <declared-path>
# The declared `scorecards.ranking` path as a file path: an absolute path as
# given, a relative one under $FM_HOME (the effective home, so an inherited
# secondmate config reads the secondmate's own home unless it is absolute).
fm_scorecard_path() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "${FM_HOME:?}" "$1" ;;
  esac
}

# fm_scorecard_load <ranking-path>
# Prints one JSON state object on stdout:
#   {"state": "ok", "path", "ranking"} for a readable, well-formed ranking
#     published within FM_SCORECARD_MAX_AGE_DAYS;
#   {"state": "absent" | "stale" | "invalid", "path", "reason"} otherwise.
# Absent and stale decide nothing; invalid is for the caller to report.
fm_scorecard_load() {
  local path=$1 problem
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    jq -cn --arg path "$path" '{state: "absent", path: $path, reason: "no ranking published at \($path)"}'
    return 0
  fi
  if [ ! -f "$path" ] || [ ! -r "$path" ]; then
    jq -cn --arg path "$path" '{state: "invalid", path: $path, reason: "ranking \($path) is not a readable file"}'
    return 0
  fi
  if ! problem=$(jq -r "$FM_SCORECARD_JQ"' sc_ranking_problem // empty' "$path" 2>/dev/null); then
    jq -cn --arg path "$path" '{state: "invalid", path: $path, reason: "ranking \($path) is not JSON"}'
    return 0
  fi
  if [ -n "$problem" ]; then
    jq -cn --arg path "$path" --arg problem "$problem" '{state: "invalid", path: $path, reason: "ranking \($path): \($problem)"}'
    return 0
  fi
  jq -c --arg path "$path" --argjson max_days "$FM_SCORECARD_MAX_AGE_DAYS" '
    (now - (.published_at | fromdateiso8601)) as $age |
    if $age > $max_days * 86400 then
      {state: "stale", path: $path, reason: "ranking published \(.published_at) is older than \($max_days) days"}
    else {state: "ok", path: $path, ranking: .} end' "$path"
}
