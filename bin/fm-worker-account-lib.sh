#!/usr/bin/env bash
# fm-worker-account-lib.sh - the single owner of the opt-in per-home worker
# and per-secondmate account pins: which runners can be pinned, how a pin file
# is parsed and resolved, the launch-time sign-in check under it, and the
# environment credentials a pinned Claude launch sheds.
#
# docs/configuration.md "Worker account pin" owns the operator-facing contract.
# Sourced by bin/fm-spawn.sh and bin/fm-control.sh.
#
# Pinnable runners, each a credential store inside a root its vendor lets a
# process select:
#   claude          CLAUDE_CONFIG_DIR     config/claude-account
#   pi, pi-signed   PI_CODING_AGENT_DIR   config/pi-account
#
# The pin is opt-in: an absent file is no pin, and the launch keeps today's
# ambient behavior byte for byte. A present file must resolve, or the launch
# refuses; nothing falls back to an ambient or vendor-default login once a
# home has declared one. `ordinary` selects the vendor default: for Claude
# that is CLAUDE_CONFIG_DIR unset, because Claude reads $CLAUDE_CONFIG_DIR/
# .claude.json and keys its macOS Keychain entry to any CLAUDE_CONFIG_DIR that
# is set, even $HOME/.claude; for Pi it is $HOME/.pi/agent. Any other value is
# one absolute path to an existing readable, searchable directory. Firstmate
# never copies credentials or changes a global login.
#
# A Pi root can hold several provider identities, so config/pi-account names
# the root on line 1 and the providers that home may spend on line 2,
# separated by spaces. A pinned Pi launch must name its provider explicitly as
# --model <provider>/<id>, and that provider must be declared; Firstmate never
# guesses a provider for an unqualified model. The canonical launch also
# passes --provider <that provider>, because without it Pi may resolve a
# provider-prefixed model under another authenticated provider. A raw Pi
# launch command is launched verbatim and cannot receive that flag, so a home
# with config/pi-account refuses raw Pi launches. A raw Claude launch command
# runs after the pinned root and shed credentials are applied, so its own
# leading CLAUDE_CONFIG_DIR or shed-credential assignment would override the
# pin; a home with config/claude-account refuses such a command.
#
# The sign-in check asks the runner itself, with only HOME, PATH, TMPDIR,
# USER, LOGNAME, and the selected root in its environment, so a credential
# variable left in the caller cannot answer for a root that has no login:
#   Claude: `claude auth status`, which exits 0 only when signed in.
#   Pi:     `pi auth check --provider <p> --json --no-refresh`; status "ready"
#           passes. `pi auth check` loads no extensions, so it answers
#           not_ready/provider_not_found for an extension-registered provider,
#           and a Pi without the command (before 0.84.1) prints no JSON. Both
#           fall through to `pi --list-models <p>`, which lists only the models
#           a root can authenticate; a row whose provider column is exactly
#           <p> passes. --no-refresh keeps the check from rewriting a root's
#           tokens while other workers use them.
# A home may also declare config/claude-account-emails: one row per Claude
# entry, `<entry> <expected-email>` with any further fields ignored, `#`
# comments and blank lines allowed, each entry written exactly as a pin or a
# list holds it. It is opt-in per entry: an absent file, or an entry without a
# row, keeps the check above byte for byte. For an entry with a row, the check
# keeps the same single `claude auth status` call but reads its JSON stdout: it
# passes only when .loggedIn is true and .email equals the expected email,
# ignoring case. Only when the JSON has no email key and names no login method
# other than claude.ai does it fall back to oauthAccount.emailAddress in the
# entry's .claude.json (~/.claude.json for ordinary); an API-key root, whose
# JSON omits the email and names its own method, refuses whatever its
# .claude.json says, and so does a null email. A mismatch, a
# missing email, or an entry with two rows refuses and names the setting, the
# entry, the expected email and the actual one, so a launch, a lead rotation,
# and a floor move all skip a slot signed in as the wrong account. Nothing here
# signs a slot out or changes it.
#
# A pinned Claude launch also unsets the environment credentials Claude ranks
# above the root's stored login, so an ambient API key or token cannot outrank
# the pin. Pi ranks a root's stored credentials above environment variables,
# and the check refuses a provider the root has not stored, so a pinned Pi
# launch unsets nothing.
#
# A home that spends several subscriptions of one runner declares them instead
# in a declared account list, each entry a root its vendor lets a process
# select:
#   claude          CLAUDE_CONFIG_DIR     config/claude-accounts
#   codex           CODEX_HOME            config/codex-accounts
# One entry per line, each `ordinary` or an absolute path exactly as a pin
# would hold it, with no blank lines, duplicates, or control characters, and an
# optional final newline. `ordinary` unsets the variable, so the runner uses its
# default root (~/.claude or ~/.codex). The list is opt-in in the same way:
# absent, nothing here changes. Present, every ship or scout launch of that
# runner names one declared entry with --account; Firstmate chooses it at
# intake (bin/fm-<runner>-account-quota.sh measures each entry) and never
# defaults to the first entry, another entry, or the ambient account. The named
# entry passes the same root, raw-command, and sign-in refusals as a pin and is
# recorded as account=, which a ship or scout relaunch reuses unless an
# explicit --account moves it. config/claude-accounts replaces the home-wide
# Claude pin, which must then be absent, and a local Claude secondmate's agent
# never draws from it: it needs its own per-secondmate pin. Codex has no pin,
# so a Codex secondmate's agent launches exactly as it would without the list.
# Codex's sign-in check is `codex login status`, which exits 0 only when the
# selected CODEX_HOME holds a login and ignores environment credentials.
#
# A home may instead declare config/secondmate-claude-accounts, in the same
# format, for its Claude leads alone;
# then every local Claude lead ROTATES across that list on every fresh launch
# and relaunch (fm_worker_account_rotate), whatever config/claude-accounts
# says, and ships and scouts never read it. Absent, a lead keeps its pin as
# before. One multi-lane read (bin/fm-claude-account-quota.sh --leads)
# measures every entry; an entry clears the floor only when every quota scope
# it reports reads at least FM_CLAUDE_ACCOUNT_FLOOR percent left (10, the
# captain's rule; every scope, because a lead launched on its default model
# cannot name the one it will spend), and an unreadable or uncertain entry
# never clears it. The lead's own
# per-secondmate pin comes first when it is declared and clears the floor;
# the other cleared entries follow by most remaining. Each candidate is tried
# once, in that order, against the same root, raw-command, and sign-in
# refusals as a pin, and the first that passes is the launch's account=; an
# entry that fails moves to the next, never looping. When none clears the
# floor or every one fails, the launch refuses with one line naming each
# entry's reading, and nothing launches.
#
# A home may also declare config/worker-claude-accounts, in the same format: the
# Claude logins its ships and scouts may be MOVED to when the one they run on
# falls to the floor (bin/fm-worker-account-floor.sh owns that move). Spawn
# never reads it, so a fresh launch still takes the pin or the --account chosen
# from config/claude-accounts. It only widens what --account may name for a
# Claude ship or scout, beside a pin or a list: an entry of either list is
# accepted, and a relaunch keeps a recorded account that either list declares.

_FM_WORKER_ACCOUNT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-timeout-lib.sh
. "$_FM_WORKER_ACCOUNT_LIB_DIR/fm-timeout-lib.sh"

FM_WORKER_ACCOUNT_CHECK_SECONDS=${FM_WORKER_ACCOUNT_CHECK_SECONDS:-30}
FM_CLAUDE_ACCOUNT_FLOOR=${FM_CLAUDE_ACCOUNT_FLOOR:-10}

# Credentials Claude Code ranks above the /login stored in its config root
# (code.claude.com/docs/en/authentication, "Authentication precedence"; the
# Claude Platform on AWS and Bedrock Mantle switches from
# code.claude.com/docs/en/env-vars).
FM_WORKER_ACCOUNT_CLAUDE_SHED="CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY CLAUDE_CODE_USE_ANTHROPIC_AWS CLAUDE_CODE_USE_MANTLE ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_PROFILE ANTHROPIC_FEDERATION_RULE_ID"
# Credentials Codex can spend instead of the login stored in CODEX_HOME: an API
# key (codex exec honors it) and an agent-identity access token. OPENAI_API_KEY
# is not one; Codex reads it only through `codex login --with-api-key`.
FM_WORKER_ACCOUNT_CODEX_SHED="CODEX_API_KEY CODEX_ACCESS_TOKEN"

# fm_worker_account_root_var <harness>
# Prints the variable a declared account list entry selects; returns 1 for a
# runner without a list.
fm_worker_account_root_var() {
  case "$1" in
  claude) printf '%s\n' CLAUDE_CONFIG_DIR ;;
  codex) printf '%s\n' CODEX_HOME ;;
  *) return 1 ;;
  esac
}

# fm_worker_account_list_file <harness>
# Prints the declared account list file name for a runner that has one;
# returns 1 for any other.
fm_worker_account_list_file() {
  case "$1" in
  claude) printf '%s\n' claude-accounts ;;
  codex) printf '%s\n' codex-accounts ;;
  *) return 1 ;;
  esac
}

# fm_worker_account_label <harness>
fm_worker_account_label() {
  case "$1" in
  claude) printf '%s\n' Claude ;;
  codex) printf '%s\n' Codex ;;
  *) printf '%s\n' "$1" ;;
  esac
}

# fm_worker_account_file <harness>
# Prints the pin file name for a pinnable runner; returns 1 for any other.
fm_worker_account_file() {
  case "$1" in
  claude) printf '%s\n' claude-account ;;
  pi | pi-signed) printf '%s\n' pi-account ;;
  *) return 1 ;;
  esac
}

# fm_worker_account_read <harness> <file>
# Prints "declared<TAB>providers" for a valid pin, where declared is
# `ordinary` or the absolute path and providers is empty for Claude. The final
# newline is optional; any other control byte, including a CR, is malformed.
# Parses bytes before the shell can drop NULs or trailing newlines; paths are
# literal, never shell expressions. Returns 0 on success, 3 when the file does
# not exist, 4 when it cannot be inspected (one error already printed), 5 when
# it is not a readable regular file, and 6 when it is malformed.
fm_worker_account_read() {
  perl -MErrno=ENOENT -e '
    my ($harness, $f) = @ARGV;
    unless (lstat $f) {
      exit 3 if $! == ENOENT;
      print STDERR "error: cannot inspect configuration source at $f: $!\n";
      exit 4;
    }
    (-f $f && -r _) or exit 5;
    open(my $fh, "<", $f) or exit 5;
    my $body = do { local $/; <$fh> } // "";
    if ($harness eq "claude") {
      $body =~ /\A(ordinary|\/[^\x00-\x1f\x7f]*)\n?\z/ or exit 6;
      print $1, "\t";
    } else {
      $body =~ /\A(ordinary|\/[^\x00-\x1f\x7f]*)\n([A-Za-z0-9][A-Za-z0-9._-]*(?: +[A-Za-z0-9][A-Za-z0-9._-]*)*)\n?\z/ or exit 6;
      print $1, "\t", $2;
    }
  ' -- "$1" "$2"
}

# fm_worker_account_config <harness> <config-dir> [<secondmate-id>]
# Prints the directory containing the applicable pin. Only a missing per-mate
# file falls back to the home pin; unreadable or malformed files still select
# the override so the ordinary parser refuses them. Non-pinnable runners and
# ordinary workers keep the supplied directory unchanged.
fm_worker_account_config() {
  local harness=$1 config=$2 mate=${3:-} file candidate rc
  if [ -z "$mate" ] || ! file=$(fm_worker_account_file "$harness"); then
    printf '%s\n' "$config"
    return 0
  fi
  candidate="$config/secondmate-accounts/$mate"
  fm_worker_account_read "$harness" "$candidate/$file" >/dev/null
  rc=$?
  case "$rc" in
  3) printf '%s\n' "$config" ;;
  4) return 1 ;;
  *) printf '%s\n' "$candidate" ;;
  esac
}

# fm_worker_account_resolve <harness> <config-dir> <setting>
# Prints "declared<TAB>root<TAB>providers" for a valid pin, where root is the
# directory the launch selects (empty for ordinary Claude, meaning
# CLAUDE_CONFIG_DIR unset). Prints nothing and returns 0 when the runner is
# not pinnable or the home has no pin. On refusal prints one error naming the
# file and returns 1.
fm_worker_account_resolve() {
  local harness=$1 config=$2 setting=$3 file cfg token rc declared root fallback
  file=$(fm_worker_account_file "$harness") || return 0
  cfg="$config/$file"
  token=$(fm_worker_account_read "$harness" "$cfg")
  rc=$?
  case "$rc" in
  0) ;;
  3) return 0 ;;
  4) return 1 ;;
  5)
    echo "error: $setting must be a readable regular file: $cfg" >&2
    return 1
    ;;
  *)
    if [ "$file" = pi-account ]; then
      echo "error: $setting must hold 'ordinary' or one absolute path on line 1 and the providers this home may spend on line 2, separated by spaces, with no other lines or control characters: $cfg" >&2
    else
      echo "error: $setting must hold 'ordinary' or one absolute path on a single line with no control characters: $cfg" >&2
    fi
    return 1
    ;;
  esac
  declared=${token%%$'\t'*}
  root=$declared
  # shellcheck disable=SC2088  # The fallbacks are literal text for the refusal.
  case "$harness" in
  claude) fallback='~/.claude with CLAUDE_CONFIG_DIR unset' ;;
  *) fallback='~/.pi/agent' ;;
  esac
  if [ "$declared" = ordinary ]; then
    case "$harness" in
    claude) root= ;;
    *) root="${HOME:?HOME is required to resolve an ordinary Pi account}/.pi/agent" ;;
    esac
  fi
  if [ -n "$root" ] && { [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; }; then
    echo "error: $setting must name a readable, searchable existing directory (ordinary means $fallback): $cfg -> $root" >&2
    return 1
  fi
  printf '%s\t%s\t%s\n' "$declared" "$root" "${token#*$'\t'}"
}

# fm_worker_account_list <harness> <config-dir> [<list-file>]
# Prints the entries the runner's declared account list holds, one per line,
# or, for Claude, those of config/<list-file> (the lead rotation passes
# secondmate-claude-accounts, the worker floor worker-claude-accounts).
# Prints nothing and returns 0 for a runner without a list or when the list is
# absent. On a malformed or unreadable list prints one error naming the file
# and returns 1.
fm_worker_account_list() {
  local harness=$1 file cfg out rc
  file=$(fm_worker_account_list_file "$harness") || return 0
  if [ -n "${3:-}" ]; then
    [ "$harness" = claude ] || return 0
    file=$3
  fi
  cfg="$2/$file"
  out=$(perl -MErrno=ENOENT -e '
    my ($f) = @ARGV;
    unless (lstat $f) {
      exit 3 if $! == ENOENT;
      print STDERR "error: cannot inspect configuration source at $f: $!\n";
      exit 4;
    }
    (-f $f && -r _) or exit 5;
    open(my $fh, "<", $f) or exit 5;
    my $body = do { local $/; <$fh> } // "";
    $body =~ /\A(?:(?:ordinary|\/[^\x00-\x1f\x7f]*)\n)*(?:ordinary|\/[^\x00-\x1f\x7f]*)\n?\z/ or exit 6;
    my %seen;
    for my $entry (split /\n/, $body) {
      exit 7 if $seen{$entry}++;
      print $entry, "\n";
    }
  ' -- "$cfg")
  rc=$?
  case "$rc" in
  0) printf '%s\n' "$out" ;;
  3) return 0 ;;
  4) return 1 ;;
  5)
    echo "error: config/$file must be a readable regular file: $cfg" >&2
    return 1
    ;;
  7)
    echo "error: config/$file declares the same account twice: $cfg" >&2
    return 1
    ;;
  *)
    echo "error: config/$file must hold one account per line, each 'ordinary' or an absolute path, with no blank lines or control characters: $cfg" >&2
    return 1
    ;;
  esac
}

# fm_worker_account_relaunch_request <harness> <config-dir> <prior-harness> <recorded-account> <explicit-account> [<secondmate-id>]
# Prints the declared account a relaunch asks fm_worker_account_select for:
# the explicit one when given, otherwise the task's recorded account when a
# ship or scout stays on its runner and the home declares the runner's account
# list, or, for Claude, config/worker-claude-accounts names that account.
# Prints nothing otherwise, so a relaunch without either re-reads the pin
# exactly as before. Returns 1 when the explicit account holds a control
# character or a list cannot be read.
fm_worker_account_relaunch_request() {
  local harness=$1 config=$2 prior=$3 recorded=$4 explicit=$5 mate=${6:-} listed floor=''
  fm_worker_account_request_valid "$explicit" "$harness" || return 1
  if [ -n "$explicit" ] || [ -n "$mate" ]; then
    printf '%s\n' "$explicit"
    return 0
  fi
  listed=$(fm_worker_account_list "$harness" "$config") || return 1
  floor=$(fm_worker_account_list "$harness" "$config" worker-claude-accounts) || return 1
  [ "$prior" = "$harness" ] && [ -n "$recorded" ] || return 0
  # A worker the floor moved keeps that account, even beside a home pin.
  if [ -n "$listed" ] || fm_worker_account_declared "$recorded" "$floor"; then
    printf '%s\n' "$recorded"
  fi
}

# fm_worker_account_declared <entry> <listed>
# Succeeds when <entry> is exactly one line of <listed>.
fm_worker_account_declared() {
  local word
  [ -n "$1" ] || return 1
  while IFS= read -r word; do
    [ "$word" != "$1" ] || return 0
  done <<< "$2"
  return 1
}

# fm_worker_account_pi_provider <model>
# Prints the provider an explicit Pi --model <provider>/<id> names. Returns 1,
# silently, for anything else, so no caller can fall back to a guess.
fm_worker_account_pi_provider() {
  local model=$1
  case "$model" in
  */*)
    [ -n "${model%%/*}" ] && [ -n "${model#*/}" ] || return 1
    printf '%s\n' "${model%%/*}"
    ;;
  *) return 1 ;;
  esac
}

# fm_worker_account_expected_email <config-dir> <entry>
# Prints the email config/claude-account-emails expects <entry> to be signed in
# as (header). Returns 1, printing nothing, when the file or the row is absent,
# and 2 with an error when the entry has more than one row.
fm_worker_account_expected_email() {
  local file=${1:-}/claude-account-emails entry=$2 slot email rest found='' rows=0
  [ -n "${1:-}" ] && [ -f "$file" ] || return 1
  while read -r slot email rest || [ -n "${slot:-}" ]; do
    case "$slot" in '' | '#'*) continue ;; esac
    [ "$slot" = "$entry" ] || continue
    rows=$((rows + 1))
    found=$email
  done < "$file"
  if [ "$rows" -gt 1 ]; then
    echo "error: config/claude-account-emails has $rows rows for $entry; keep exactly one" >&2
    return 2
  fi
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}

# fm_worker_account_recorded_email <entry>
# Prints oauthAccount.emailAddress from the entry's own .claude.json
# (~/.claude.json for ordinary), or nothing. Reads no credential.
fm_worker_account_recorded_email() {
  local json
  if [ "$1" = ordinary ]; then json=${HOME:-}/.claude.json; else json=$1/.claude.json; fi
  jq -r '.oauthAccount.emailAddress // empty' "$json" 2>/dev/null
}

# fm_worker_account_check <harness> <declared> <root> <executable> [<provider>] [<setting>] [<config-dir>]
# Returns 0 only when the runner's own check says the selected root is signed
# in for this launch, and, for a Claude entry config/claude-account-emails
# lists, signed in as its expected email; otherwise prints one error and
# returns 1. FM_WORKER_ACCOUNT_CHECK_WHY names the failure for a caller that
# summarizes it: signed-out or wrong-account.
fm_worker_account_check() {
  local harness=$1 declared=$2 root=$3 executable=$4 provider=${5:-} setting=${6:-} config=${7:-} out verdict name
  local expected='' actual='' rc
  FM_WORKER_ACCOUNT_CHECK_WHY=signed-out
  [ -n "$setting" ] || setting="config/$(fm_worker_account_file "$harness")"
  local -a clean=(env -i "HOME=${HOME:-}" "PATH=${PATH:-}")
  for name in TMPDIR USER LOGNAME; do
    [ -z "${!name:-}" ] || clean+=("$name=${!name}")
  done
  case "$harness" in
  claude)
    [ -z "$root" ] || clean+=("CLAUDE_CONFIG_DIR=$root")
    expected=$(fm_worker_account_expected_email "$config" "$declared"); rc=$?
    if [ "$rc" = 2 ]; then
      FM_WORKER_ACCOUNT_CHECK_WHY=wrong-account
      return 1
    fi
    if [ -z "$expected" ]; then
      if fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
        "$executable" auth status >/dev/null 2>&1 </dev/null; then
        return 0
      fi
    elif out=$(fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
      "$executable" auth status 2>/dev/null </dev/null); then
      verdict=$(printf '%s\n' "$out" | jq -r '
        if type != "object" or .loggedIn != true then "signed-out"
        elif has("email") then "email\t\(.email // "")"
        elif (.authMethod // "claude.ai") == "claude.ai" then "omitted"
        else "method\t\(.authMethod)"
        end' 2>/dev/null)
      case "$verdict" in
      omitted) actual=$(fm_worker_account_recorded_email "$declared") ;;
      email*) actual=${verdict#email$'\t'} ;;
      method*)
        FM_WORKER_ACCOUNT_CHECK_WHY=wrong-account
        echo "error: $setting pins Claude to $declared, which config/claude-account-emails expects to be signed in as $expected, but it is signed in with ${verdict#method$'\t'}, not a Claude account login; nothing was signed out" >&2
        return 1
        ;;
      '')
        FM_WORKER_ACCOUNT_CHECK_WHY=wrong-account
        echo "error: $setting pins Claude to $declared, which config/claude-account-emails expects to be signed in as $expected, but claude auth status printed no readable JSON, so the account cannot be verified; nothing was signed out" >&2
        return 1
        ;;
      esac
      if [ "$verdict" != signed-out ] && [ -n "$verdict" ]; then
        if [ -n "$actual" ] && [ "$(printf '%s' "$actual" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')" ]; then
          return 0
        fi
        FM_WORKER_ACCOUNT_CHECK_WHY=wrong-account
        echo "error: $setting pins Claude to $declared, which config/claude-account-emails expects to be signed in as $expected, but it is signed in as ${actual:-an account with no email}; nothing was signed out; re-sign it as $expected or fix config/claude-account-emails" >&2
        return 1
      fi
    fi
    if [ -n "$root" ]; then
      echo "error: $setting pins Claude workers to $root, which is not signed in (claude auth status); sign in with CLAUDE_CONFIG_DIR=$root claude, then /login, or change the pin" >&2
    else
      echo "error: $setting pins Claude workers to the ordinary account, which is not signed in (claude auth status); sign in with env -u CLAUDE_CONFIG_DIR claude, then /login, or change the pin" >&2
    fi
    return 1
    ;;
  pi | pi-signed)
    clean+=("PI_CODING_AGENT_DIR=$root")
    out=$(fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
      "$executable" auth check --provider "$provider" --json --no-refresh 2>/dev/null </dev/null)
    verdict=$(printf '%s\n' "$out" | jq -r '
      if type != "object" or (has("status") | not) then "list"
      elif .status == "ready" then "ready"
      elif .status == "not_ready" and .reason == "provider_not_found" then "list"
      else "\(.status) \(.reason // "")"
      end' 2>/dev/null)
    case "${verdict:-list}" in
    ready) return 0 ;;
    list)
      if out=$(fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
        "$executable" --list-models "$provider" 2>/dev/null </dev/null) &&
        printf '%s\n' "$out" | awk -v p="$provider" 'NR > 1 && $1 == p { found = 1; exit } END { exit !found }'; then
        return 0
      fi
      verdict="no model listed for provider $provider"
      ;;
    esac
    echo "error: $setting pins Pi workers to $declared, which is not signed in for provider '$provider' ($verdict); sign in with PI_CODING_AGENT_DIR=$root $harness, then /login, or change the pin" >&2
    return 1
    ;;
  codex)
    [ -z "$root" ] || clean+=("CODEX_HOME=$root")
    if fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
      "$executable" login status >/dev/null 2>&1 </dev/null; then
      return 0
    fi
    if [ -n "$root" ]; then
      echo "error: $setting pins Codex workers to $root, which is not signed in (codex login status); sign in with CODEX_HOME=$root codex login, or change $setting" >&2
    else
      echo "error: $setting pins Codex workers to the ordinary account, which is not signed in (codex login status); sign in with env -u CODEX_HOME codex login, or change $setting" >&2
    fi
    return 1
    ;;
  esac
  return 0
}

# fm_worker_account_request_valid <account> [<harness>]
# Refuses an --account value holding a control character. Declared entries
# never hold one, and a newline would otherwise split the value before the
# whole-entry membership check or the account= record sees it.
fm_worker_account_request_valid() {
  local list
  case "$1" in
  *[[:cntrl:]]*)
    list=$(fm_worker_account_list_file "${2:-}") || list='claude-accounts or config/codex-accounts'
    echo "error: --account must name one config/$list entry exactly, with no control characters" >&2
    return 1
    ;;
  esac
}

# fm_worker_account_select <harness> <config-dir> <model> <executable> [<raw-command>] [<secondmate-id>] [<account>]
# The whole launch-time decision. Prints nothing for an unpinned runner, so
# the caller keeps today's launch unchanged. For a pinned one, a ship or scout
# launching on a declared account list entry named by <account> (for a Claude
# one, also an entry of config/worker-claude-accounts), or a Claude lead
# rotating across config/secondmate-claude-accounts, prints
# "declared<TAB>root<TAB>provider", where provider is the Pi launch model's
# own (empty for Claude and Codex), after the model guard and the sign-in
# check pass. On refusal prints one error and returns 1.
# bin/fm-spawn.sh runs it before any endpoint exists, and bin/fm-control.sh
# before a relaunch stops the live agent.
fm_worker_account_select() {
  local harness=$1 config=$2 model=$3 executable=$4 raw=${5:-} mate=${6:-} account=${7:-}
  local selection declared root providers word provider='' selected_config setting listed floor='' count rotate=0 pinned lead_listed=''
  local list_file pin_file label root_var ordinary_root
  fm_worker_account_request_valid "$account" "$harness" || return 1
  list_file=$(fm_worker_account_list_file "$harness") || list_file=
  pin_file=$(fm_worker_account_file "$harness") || pin_file=
  label=$(fm_worker_account_label "$harness")
  if [ -n "$account" ] && [ -z "$list_file" ]; then
    echo "error: --account names one entry of config/claude-accounts or config/codex-accounts and applies to Claude and Codex workers only, not $harness" >&2
    return 1
  fi
  if [ -n "$account" ] && [ -n "$mate" ]; then
    if [ -n "$pin_file" ]; then
      echo "error: --account applies to ships and scouts; secondmate $mate launches on its own config/secondmate-accounts/$mate/$pin_file pin" >&2
    else
      echo "error: --account applies to ships and scouts; secondmate $mate launches as it would without config/$list_file" >&2
    fi
    return 1
  fi
  # A secondmate without a pin file (Codex) never reads the ship list.
  [ -n "$mate" ] && [ -z "$pin_file" ] && return 0
  listed=$(fm_worker_account_list "$harness" "$config") || return 1
  [ -z "$account" ] || floor=$(fm_worker_account_list "$harness" "$config" worker-claude-accounts) || return 1
  if [ -z "$listed" ] && [ -z "$floor" ] && [ -n "$account" ]; then
    echo "error: --account '$account' needs config/$list_file, which this home does not declare" >&2
    return 1
  fi
  if [ -n "$listed" ] && [ -n "$pin_file" ] && { [ -e "$config/$pin_file" ] || [ -L "$config/$pin_file" ]; }; then
    echo "error: config/$list_file and config/$pin_file are both present; keep the account list or the single pin, not both" >&2
    return 1
  fi
  [ -z "$mate" ] || lead_listed=$(fm_worker_account_list "$harness" "$config" secondmate-claude-accounts) || return 1
  if [ -n "$lead_listed" ]; then
    # A lead rotates across its own list; its own pin, when present, is only
    # the preferred candidate.
    rotate=1
    selected_config=$(fm_worker_account_config "$harness" "$config" "$mate") || return 1
    pinned=
    if [ "$selected_config" != "$config" ]; then
      setting="$selected_config/$pin_file"
      selection=$(fm_worker_account_resolve "$harness" "$selected_config" "$setting") || return 1
      pinned=${selection%%$'\t'*}
    fi
    setting=config/secondmate-claude-accounts
  elif [ -z "$mate" ] && { [ -n "$listed" ] || [ -n "$account" ]; }; then
    setting=config/$list_file
    if [ -z "$account" ]; then
      count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
      echo "error: $setting declares $count $label accounts, so a $label ship or scout launch must name one with --account; bin/fm-$harness-account-quota.sh measures each, and Firstmate never picks a default" >&2
      return 1
    fi
    if ! fm_worker_account_declared "$account" "$listed"; then
      fm_worker_account_declared "$account" "$floor" || {
        if [ -n "$listed" ]; then
          echo "error: account '$account' is not declared in $setting${floor:+ or config/worker-claude-accounts}; name a declared entry with --account" >&2
        else
          echo "error: account '$account' is not declared in config/worker-claude-accounts; name a declared entry with --account" >&2
        fi
        return 1
      }
      setting=config/worker-claude-accounts
    fi
    declared=$account
    root=$account
    [ "$declared" != ordinary ] || root=
    if [ -n "$root" ] && { [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; }; then
      root_var=$(fm_worker_account_root_var "$harness")
      # shellcheck disable=SC2088  # Literal text for the refusal.
      ordinary_root='~/.claude'
      # shellcheck disable=SC2088  # Literal text for the refusal.
      [ "$harness" != codex ] || ordinary_root='~/.codex'
      echo "error: $setting must name readable, searchable existing directories (ordinary means $ordinary_root with $root_var unset): $root" >&2
      return 1
    fi
    providers=
  elif [ -z "$pin_file" ]; then
    return 0
  else
    selected_config=$(fm_worker_account_config "$harness" "$config" "$mate") || return 1
    setting="config/$pin_file"
    [ "$selected_config" = "$config" ] || setting="$selected_config/$pin_file"
    if [ -n "$listed" ] && [ "$selected_config" = "$config" ]; then
      echo "error: config/$list_file chooses accounts for ships and scouts only; secondmate $mate needs its own pin in config/secondmate-accounts/$mate/$pin_file" >&2
      return 1
    fi
    selection=$(fm_worker_account_resolve "$harness" "$selected_config" "$setting") || return 1
    if [ -z "$selection" ]; then
      [ "$selected_config" = "$config" ] && return 0
      echo "error: secondmate account pin disappeared during selection: $setting" >&2
      return 1
    fi
    declared=${selection%%$'\t'*}
    root=${selection#*$'\t'}
    providers=${root#*$'\t'}
    root=${root%%$'\t'*}
  fi
  case "$harness" in
  claude | codex)
    root_var=$(fm_worker_account_root_var "$harness")
    for word in $raw; do
      case "$word" in
      [A-Za-z_]*=*)
        case " $root_var $(fm_worker_account_shed_vars "$harness") " in
        *" ${word%%=*} "*)
          echo "error: $setting pins $label workers, but the raw launch command sets ${word%%=*}, which would override the pinned account; remove ${word%%=*} from the raw command, or change or remove $setting" >&2
          return 1
          ;;
        esac
        ;;
      *) break ;;
      esac
    done
    ;;
  *)
    if [ -n "$raw" ]; then
      echo "error: $setting pins Pi workers, and a raw Pi launch command runs verbatim, so it cannot carry the pinned --provider; launch with --harness $harness and --model <provider>/<id> instead" >&2
      return 1
    fi
    provider=$(fm_worker_account_pi_provider "$model") || {
      echo "error: $setting pins Pi workers to providers ($providers), so a Pi launch needs --model <provider>/<id> naming one of them; '${model:-none}' names no provider, and Firstmate does not guess one" >&2
      return 1
    }
    case " $providers " in
    *" $provider "*) ;;
    *)
      echo "error: $setting pins Pi workers to providers ($providers), but --model '$model' names provider '$provider'" >&2
      return 1
      ;;
    esac
    ;;
  esac
  if [ "$rotate" -eq 1 ]; then
    fm_worker_account_rotate "$config" "$mate" "$executable" "$pinned" "$lead_listed"
    return
  fi
  fm_worker_account_check "$harness" "$declared" "$root" "$executable" "$provider" "$setting" "$config" || return 1
  printf '%s\t%s\t%s\n' "$declared" "$root" "$provider"
}

# fm_worker_account_quota_table <readings>
# Turns bin/fm-claude-account-quota.sh output into one line per measured entry,
# in its order: entry<TAB>cleared|low|unread<TAB>least percent left across the
# entry's scopes (- when unread)<TAB>why it is unread. An entry clears only
# when every scope reads at least FM_CLAUDE_ACCOUNT_FLOOR percent left; any
# uncertainty leaves it unread, never cleared. A read that printed no entry
# yields one line with an empty entry, state none, and the read's own error.
fm_worker_account_quota_table() {
  printf '%s\n' "$1" | awk -F '  ' -v floor="$FM_CLAUDE_ACCOUNT_FLOOR" '
    /^  error: / { err = substr($0, 10) }
    /^  row: / {
      e = substr($2, 6)
      if (!(e in seen)) { seen[e] = 1; order[++n] = e }
      if ($4 ~ /^uncertainty: /) { why[e] = substr($4, 14); next }
      for (i = 4; i <= NF; i++) if ($i ~ /^remaining=/) {
        v = substr($i, 11); sub(/%$/, "", v)
        if (v !~ /^[0-9]+([.][0-9]+)?$/) { why[e] = "no percent left reported"; continue }
        if (!(e in low) || v + 0 < low[e]) low[e] = v + 0
      }
    }
    END {
      for (i = 1; i <= n; i++) {
        e = order[i]
        if (e in why) printf "%s\tunread\t-\t%s\n", e, why[e]
        else if (!(e in low)) printf "%s\tunread\t-\tno quota scope reported\n", e
        else printf "%s\t%s\t%s\t\n", e, (low[e] >= floor ? "cleared" : "low"), low[e]
      }
      if (n == 0) printf "\tnone\t-\t%s\n", (err != "" ? err : "the quota read printed no account")
    }'
}

# fm_worker_account_rotate <config-dir> <secondmate-id> <executable> <pinned-entry> <listed>
# The lead rotation (header). Prints "declared<TAB>root<TAB>" for the first
# candidate that clears the floor and passes its launch refusals; otherwise
# prints one error naming every entry's reading and returns 1.
fm_worker_account_rotate() {
  local config=$1 mate=$2 executable=$3 pinned=$4 listed=$5
  local readings table pct why root order summary failed='' candidate
  readings=$(FM_CONFIG_OVERRIDE="$config" "$_FM_WORKER_ACCOUNT_LIB_DIR/fm-claude-account-quota.sh" --leads --all-scopes 2>&1) || {
    echo "error: secondmate $mate cannot rotate Claude accounts: the quota read refused: $(printf '%s\n' "$readings" | head -n 1)" >&2
    return 1
  }
  table=$(fm_worker_account_quota_table_complete "$(fm_worker_account_quota_table "$readings")" "$listed")
  order=$(fm_worker_account_cleared_order "$table" "$pinned")
  while IFS= read -r candidate; do
    [ -n "$candidate" ] || continue
    root=$candidate
    [ "$candidate" != ordinary ] || root=
    if [ -n "$root" ] && { [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; }; then
      failed="$failed $candidate=missing"
      continue
    fi
    if fm_worker_account_check claude "$candidate" "$root" "$executable" '' config/secondmate-claude-accounts "$config" 2>/dev/null; then
      pct=$(printf '%s\n' "$table" | awk -F '\t' -v e="$candidate" '$1 == e { print $3; exit }')
      why=most-left
      [ "$candidate" != "$pinned" ] || why=pinned
      echo "note: secondmate $mate launches on Claude account $candidate ($pct% left, $why)" >&2
      printf '%s\t%s\t\n' "$candidate" "$root"
      return 0
    fi
    failed="$failed $candidate=$FM_WORKER_ACCOUNT_CHECK_WHY"
  done <<< "$order"
  summary=$(fm_worker_account_readings_summary "$table" "$failed")
  echo "error: no Claude account can launch secondmate $mate (floor ${FM_CLAUDE_ACCOUNT_FLOOR}% left)${summary:+: $summary}; nothing was launched" >&2
  return 1
}

# fm_worker_account_quota_table_complete <table> <listed>
# Adds an unread line for every <listed> entry the table lacks, carrying the
# read's own error, so every declared entry has a reading.
fm_worker_account_quota_table_complete() {
  local table=$1 listed=$2 entry
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    printf '%s\n' "$table" | awk -F '\t' -v e="$entry" '$1 == e { found = 1 } END { exit !found }' \
      || table=$(printf '%s\n%s\t%s\t%s\t%s' "$table" "$entry" unread - \
        "$(printf '%s\n' "$table" | awk -F '\t' '$2 == "none" { print $4; exit }')")
  done <<< "$listed"
  printf '%s\n' "$table"
}

# fm_worker_account_cleared_order <table> [<preferred-entry>]
# Prints the cleared entries of a quota table, one per line: <preferred-entry>
# first when it clears, then the rest by most left, ties in table order.
fm_worker_account_cleared_order() {
  local table=$1 preferred=${2:-} candidate
  if [ -n "$preferred" ] && printf '%s\n' "$table" | awk -F '\t' -v e="$preferred" '$1 == e && $2 == "cleared" { found = 1 } END { exit !found }'; then
    printf '%s\n' "$preferred"
  fi
  while IFS= read -r candidate; do
    [ -n "$candidate" ] && [ "$candidate" != "$preferred" ] || continue
    printf '%s\n' "$candidate"
  done < <(printf '%s\n' "$table" | awk -F '\t' '$2 == "cleared" { printf "%s\t%s\t%d\n", $3, $1, NR }' \
    | sort -t "$(printf '\t')" -k1,1nr -k3,3n | cut -f2)
}

# fm_worker_account_readings_summary <table> [<failed>]
# Prints every entry's reading on one line, "; "-separated, for a refusal or a
# report: "<entry> N% left", "(under the floor)" when low, "unreadable (why)"
# when unread, and the launch failure <failed> records for it as
# " <entry>=signed-out", " <entry>=wrong-account" or " <entry>=missing" words.
fm_worker_account_readings_summary() {
  local table=$1 failed=${2:-} entry state pct why summary=''
  while IFS="$(printf '\t')" read -r entry state pct why; do
    [ -n "$entry" ] || continue
    case "$state" in
      cleared) summary="$summary; $entry $pct% left" ;;
      low) summary="$summary; $entry $pct% left (under the floor)" ;;
      *) summary="$summary; $entry unreadable ($why)" ;;
    esac
    case " $failed " in
      *" $entry=signed-out "*) summary="$summary, sign-in failed" ;;
      *" $entry=wrong-account "*) summary="$summary, signed in as another account" ;;
      *" $entry=missing "*) summary="$summary, directory missing" ;;
    esac
  done <<< "$table"
  printf '%s\n' "${summary#; }"
}

# fm_worker_account_shed_vars <harness>
# Prints the environment credentials a launch on a selected Claude or Codex
# root unsets, because the runner would spend them instead of that root's login.
fm_worker_account_shed_vars() {
  case "$1" in
  claude) printf '%s\n' "$FM_WORKER_ACCOUNT_CLAUDE_SHED" ;;
  codex) printf '%s\n' "$FM_WORKER_ACCOUNT_CODEX_SHED" ;;
  esac
}

# fm_worker_account_shed <harness>
# Prints the `env` launch prefix that unsets those credentials. The caller
# appends the root assignment, or -u <root variable> for the ordinary account.
fm_worker_account_shed() {
  local var prefix=env
  for var in $(fm_worker_account_shed_vars "$1"); do
    prefix="$prefix -u $var"
  done
  printf '%s\n' "$prefix"
}
