#!/usr/bin/env bash
# shellcheck disable=SC2034 # parsed values and errors are output globals for sourcing callers.
# Shared extraction of secondmate registry summary and scope from a charter.
# Source only. FM_SECONDMATE_CHARTER and FM_SECONDMATE_SCOPE remain explicit
# caller overrides; otherwise the named sections in the filled brief are used.

normalize_registry_text() {
  awk '
    {
      gsub(/[;()]/, " ")
      gsub(/[[:space:]]+/, " ")
      sub(/^ /, "")
      sub(/ $/, "")
      if ($0 != "") out = out (out == "" ? "" : " ") $0
    }
    END { print out }
  '
}

brief_section_text() {
  local brief=$1 heading=$2
  awk -v heading="# $heading" '
    $0 == heading { in_section=1; next }
    in_section && /^# / { exit }
    in_section { print }
  ' "$brief"
}

registry_summary_for_brief() {
  local brief=$1
  if [ -n "${FM_SECONDMATE_CHARTER:-}" ]; then
    printf '%s\n' "$FM_SECONDMATE_CHARTER" | normalize_registry_text
  else
    brief_section_text "$brief" "Charter" | normalize_registry_text
  fi
}

registry_scope_for_brief() {
  local brief=$1
  if [ -n "${FM_SECONDMATE_SCOPE:-}" ]; then
    printf '%s\n' "$FM_SECONDMATE_SCOPE" | normalize_registry_text
  else
    brief_section_text "$brief" "Routing scope" | normalize_registry_text
  fi
}

# --- Charter halves (job half plus the composed shared operating half) -------
#
# A secondmate's data/charter.md is either a legacy single-file charter, which
# launches byte-for-byte as it always has, or a job half: the home's own job
# text alone, opened by the marker line below. A job half never carries the
# shared operating text; bin/fm-brief.sh is that text's one owner and
# `fm-brief.sh <id> --compose-charter <job-half>` renders it fresh at every
# launch (bin/fm-spawn.sh). The job text after the marker line is copied into
# the composed launch charter byte for byte. docs/configuration.md "Secondmate
# routes" owns the operator-facing schema.

FM_CHARTER_JOB_MARKER='FIRSTMATE_CHARTER: job-half v1'
FM_CHARTER_JOB_MARKER_LINE="$FM_CHARTER_JOB_MARKER - this file is only the job half of your charter; Firstmate composes your full charter at each launch into state/charter-launch.md in this home, so read that file for your operating contract."
# The headings the composed shared half owns. A job half that repeats one would
# give the mate two copies of a contract, so validation refuses it.
FM_CHARTER_SHARED_HEADINGS="# Operating model
# The captain and the parent channel
# Requests from the main firstmate
# Firstmate instruction inbox
# Escalation to main firstmate
# Status in the mates list
# Definition of done
# Home lead additions
# This home's lead standing lines"
FM_CHARTER_ERROR=

# True when <file>'s first line opens with the job-half marker.
fm_charter_is_job_half() {  # <file>
  local first=
  [ -f "$1" ] || return 1
  IFS= read -r first < "$1" || [ -n "$first" ] || return 1
  case "$first" in "$FM_CHARTER_JOB_MARKER"*) return 0 ;; esac
  return 1
}

# Validate a job half, setting FM_CHARTER_ERROR to the concrete problem.
fm_charter_job_validate() {  # <file>
  local file=$1 heading
  FM_CHARTER_ERROR=
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    FM_CHARTER_ERROR="the job half $file is missing"
    return 1
  fi
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    FM_CHARTER_ERROR="the job half $file is not a readable regular file"
    return 1
  fi
  if [ -n "$(LC_ALL=C tr -cd '\000' < "$file" | head -c 1)" ]; then
    FM_CHARTER_ERROR="the job half $file contains NUL bytes"
    return 1
  fi
  if ! fm_charter_is_job_half "$file"; then
    FM_CHARTER_ERROR="the job half $file does not open with the '$FM_CHARTER_JOB_MARKER' marker line"
    return 1
  fi
  if [ -z "$(fm_charter_job_body "$file" | tr -d '[:space:]')" ]; then
    FM_CHARTER_ERROR="the job half $file has no job text after its marker line"
    return 1
  fi
  if grep -Fq '{TASK}' "$file"; then
    FM_CHARTER_ERROR="the job half $file still contains the {TASK} placeholder"
    return 1
  fi
  while IFS= read -r heading; do
    if grep -Fxq -- "$heading" "$file"; then
      FM_CHARTER_ERROR="the job half $file carries the shared section '$heading', which is composed at launch; remove it from the job half"
      return 1
    fi
  done <<HEADINGS
$FM_CHARTER_SHARED_HEADINGS
HEADINGS
  return 0
}

# Print the job text: every byte after the marker line.
fm_charter_job_body() {  # <file>
  tail -n +2 -- "$1"
}

# --- Status field (field 8 of a numbered job half) ---------------------------
# The mates list (data/secondmates.md) is the one owner of a mate's status;
# a job half's "## 8. Status" field carries a rendered copy whose first line
# bin/fm-secondmate-status.sh rewrites. Readers compare the two and treat a
# disagreement as paused (bin/fm-secondmate-registry-lib.sh).

FM_CHARTER_STATUS=
FM_CHARTER_STATUS_SINCE=

# The rendered first line of field 8 for <status> since <date>.
fm_charter_status_line() {  # <active|paused|ended> <YYYY-MM-DD>
  local word
  case "$1" in
    active) word=Active ;;
    paused) word=Paused ;;
    ended) word=Ended ;;
    *) return 1 ;;
  esac
  printf '%s (since %s, from the mates list).\n' "$word" "$2"
}

# Read field 8 of <file>. Returns 0 with FM_CHARTER_STATUS and
# FM_CHARTER_STATUS_SINCE set, 2 when the file has no status field, and 1 when
# the field is present but its first line does not render a status.
fm_charter_status_read() {  # <file>
  local line rc=0
  FM_CHARTER_STATUS=
  FM_CHARTER_STATUS_SINCE=
  [ -f "$1" ] || return 2
  line=$(awk '
    /^## 8\. Status[[:space:]]*$/ { found=1; next }
    found && /^#/ { exit }
    found && $0 !~ /^[[:space:]]*$/ { print; exit }
    END { if (!found) exit 2 }
  ' "$1") || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  if [[ "$line" =~ ^(Active|Paused|Ended)[[:space:]]+\(since[[:space:]]+([0-9]{4}-[0-9]{2}-[0-9]{2}) ]]; then
    FM_CHARTER_STATUS=$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')
    FM_CHARTER_STATUS_SINCE=${BASH_REMATCH[2]}
    return 0
  fi
  return 1
}

# Rewrite the first line of field 8 in <file> atomically, leaving every other
# byte of the file as it was. Returns 2 when the file has no status field.
fm_charter_status_write() {  # <file> <status> <YYYY-MM-DD>
  local file=$1 rendered tmp rc=0
  rendered=$(fm_charter_status_line "$2" "$3") || return 1
  grep -Eq '^## 8\. Status[[:space:]]*$' "$file" 2>/dev/null || return 2
  tmp=$(mktemp "$(dirname "$file")/.charter-status.XXXXXX") || return 1
  # Copy first so the rewrite keeps the file's mode, then replace the bytes.
  cp -p -- "$file" "$tmp" || { rm -f -- "$tmp"; return 1; }
  awk -v rendered="$rendered" '
    done_ { print; next }
    /^## 8\. Status[[:space:]]*$/ { print; found=1; next }
    found && /^#/ { print rendered; print ""; done_=1; print; next }
    found && $0 !~ /^[[:space:]]*$/ { print rendered; done_=1; next }
    found { print; next }
    { print }
    END { if (found && !done_) print rendered }
  ' "$file" > "$tmp" || rc=$?
  [ "$rc" -ne 0 ] || mv -f -- "$tmp" "$file" || rc=$?
  [ "$rc" -eq 0 ] || rm -f -- "$tmp"
  return "$rc"
}
