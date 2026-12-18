#!/usr/bin/env bash
# Behavior of bin/fm-kb.py on synthetic homes: ranked multi-word search,
# archived exclusion, stale reporting, malformed frontmatter, read-only
# sources, and the disposable index rebuilding after corruption.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KB_CLI="$ROOT/bin/fm-kb.py"
TODAY=$(date +%F)

# make_home: prints a fresh FM_HOME whose sibling user-home holds ~/playbooks.
make_home() {
  local root home
  root=$(fm_test_tmproot fm-kb) || fail "could not create a temp root"
  home="$root/home"
  mkdir -p "$home/data/kb/ops" "$home/data/kb/clients/acme" "$root/user/playbooks"
  cat > "$home/data/kb/ops/billing.md" <<'EOF'
---
id: ops-billing
domain: ops
updated: 2001-02-03
status: active
tags: [billing, ledger]
---
# Billing

Monthly close runs on the first business day.
Each invoice is checked against the ledger before reconciliation closes.
EOF
  cat > "$home/data/kb/ops/bank-feeds.md" <<'EOF'
---
id: ops-bank-feeds
domain: ops
updated: 2001-02-04
---
Reconciliation of bank feeds happens weekly.
EOF
  cat > "$home/data/kb/clients/acme/hosting.md" <<EOF
---
id: acme-hosting
domain: client:acme
updated: $TODAY
status: active
---
The site runs on a managed host with nightly backups.
EOF
  cat > "$home/data/kb/ops/legacy.md" <<'EOF'
---
id: ops-legacy
domain: ops
updated: 2000-01-01
status: archived
---
Invoice reconciliation used to be a manual spreadsheet.
EOF
  cat > "$home/data/kb/ops/replaced.md" <<'EOF'
---
id: ops-replaced
domain: ops
updated: 2000-01-01
status: Superseded
---
Invoice reconciliation moved to the old tool.
EOF
  printf '# Release playbook\n\nStatus: approved\nShip only after the invoice export passes.\n' > "$root/user/playbooks/release.md"
  printf '%s\n' "$home"
}

# kb <home> <args...>: runs the CLI against <home> with its sibling user-home.
kb() {
  local home=$1
  shift
  FM_HOME="$home" HOME="${home%/home}/user" "$KB_CLI" "$@"
}

file_mode() {
  python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$1"
}

source_digest() {
  local home=$1
  find "$home/data/kb" "${home%/home}/user/playbooks" -type f -name '*.md' -print | LC_ALL=C sort |
    while IFS= read -r f; do cksum "$f"; done
}

test_search_ranks_reordered_multiword_hits_first() {
  local home out first
  home=$(make_home)
  out=$(kb "$home" search "reconciliation invoice") || fail "search exited non-zero"
  first=$(printf '%s\n' "$out" | head -n 1)
  assert_equals "ops-billing | ops | 2001-02-03 | data/kb/ops/billing.md:11 | Each invoice is checked against the ledger before reconciliation closes." \
    "$first" "the doc holding both words, reordered and apart, must rank first with its date and path:line"
  assert_contains "$out" "ops-bank-feeds | ops | 2001-02-04 | data/kb/ops/bank-feeds.md:6 | Reconciliation of bank feeds happens weekly." \
    "a doc holding one query word must still be found"
  assert_contains "$out" "release | playbook | unknown | ~/playbooks/release.md:4 |" "the playbooks folder must be searched in place"
  assert_not_contains "$out" "acme-hosting" "a doc with no query word must not match"
  out=$(kb "$home" search "reconciliation invoice" --domain ops --limit 1) || fail "limited search exited non-zero"
  assert_equals "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "--limit must cap the hit count"
  assert_contains "$out" "ops-billing" "--domain must keep matching docs"
  pass "search ranks multi-word BM25 hits with date and path:line, across kb and playbooks"
}

test_archived_and_superseded_are_excluded_by_default() {
  local home out
  home=$(make_home)
  out=$(kb "$home" search "invoice reconciliation") || fail "search exited non-zero"
  assert_not_contains "$out" "ops-legacy" "an archived doc leaked into default results"
  assert_not_contains "$out" "ops-replaced" "a superseded doc leaked into default results"
  out=$(kb "$home" search "invoice reconciliation" --include-archived) || fail "search exited non-zero"
  assert_contains "$out" "ops-legacy | ops | 2000-01-01 | data/kb/ops/legacy.md:7 |" "--include-archived must show archived docs"
  assert_contains "$out" "ops-replaced" "--include-archived must show superseded docs"
  pass "archived and superseded docs stay out unless --include-archived"
}

test_stale_lists_old_and_undated_active_docs() {
  local home out
  home=$(make_home)
  out=$(kb "$home" stale --days 30) || fail "stale exited non-zero"
  assert_equals "release | playbook | unknown | ~/playbooks/release.md
ops-billing | ops | 2001-02-03 | data/kb/ops/billing.md
ops-bank-feeds | ops | 2001-02-04 | data/kb/ops/bank-feeds.md" "$out" "stale must list undated first, then oldest, and skip fresh and archived docs"
  out=$(kb "$home" stale --days 100000 --domain ops) || fail "stale with a domain exited non-zero"
  assert_equals "" "$out" "a window wider than every dated doc must leave only undated docs, and --domain must drop the playbook"
  pass "stale reports active docs older than --days or undated"
}

test_malformed_frontmatter_is_indexed_without_crashing() {
  local home out err
  home=$(make_home)
  printf -- '---\nid: never-closed\nupdated: 2026-13-45\n: no key\n\nThe vendor invoice portal moved.\n' > "$home/data/kb/clients/acme/broken.md"
  printf -- '---\nid: bad-date\ndomain: ops\nupdated: someday\n---\nInvoice approvals need two people.\n' > "$home/data/kb/ops/bad-date.md"
  err="${home%/home}/err"
  out=$(kb "$home" search "vendor portal" 2>"$err") || fail "search over malformed frontmatter exited non-zero"
  assert_contains "$out" "broken | - | unknown | data/kb/clients/acme/broken.md:6 | The vendor invoice portal moved." \
    "an unclosed block must index the whole file under its file name"
  out=$(kb "$home" stale 2>>"$err") || fail "stale over malformed frontmatter exited non-zero"
  assert_contains "$out" "bad-date | ops | unknown | data/kb/ops/bad-date.md" "an invalid updated date must be reported as unknown"
  assert_no_grep "Traceback" "$err" "malformed frontmatter produced a traceback"
  pass "malformed or missing frontmatter degrades to defaults without crashing"
}

test_corrupt_index_is_rebuilt_automatically() {
  local home db out err
  home=$(make_home)
  db="$home/state/.kb-index.sqlite"
  kb "$home" index >/dev/null || fail "initial index failed"
  printf 'not a database\n' > "$db"
  printf 'junk' > "$db-wal"
  err="${home%/home}/err"
  out=$(kb "$home" search ledger 2>"$err") || fail "search over a corrupt index exited non-zero"
  assert_contains "$out" "ops-billing" "search after corruption lost its hit"
  assert_no_grep "Traceback" "$err" "a corrupt index produced a traceback"
  assert_equals "SQLite format 3" "$(head -c 15 "$db")" "the corrupt index was not replaced by a real database"
  assert_equals "0o600" "$(file_mode "$db")" "the rebuilt index must be private"
  pass "a corrupt index is deleted and rebuilt on the next query"
}

test_index_get_and_lazy_sync_never_touch_sources() {
  local home before out
  home=$(make_home)
  before=$(source_digest "$home")
  out=$(kb "$home" index) || fail "index exited non-zero"
  assert_equals "fm-kb: indexed 6 docs into state/.kb-index.sqlite" "$out" "index must rebuild every source"
  assert_equals "0o600" "$(file_mode "$home/state/.kb-index.sqlite")" "the index must be created private"
  out=$(kb "$home" get ops-billing) || fail "get by id exited non-zero"
  assert_contains "$(printf '%s\n' "$out" | head -n 1)" "id: ops-billing | domain: ops | updated: 2001-02-03 (" "get must lead with freshness"
  assert_contains "$out" "Each invoice is checked against the ledger" "get must print the doc"
  kb "$home" get data/kb/ops/bank-feeds.md >/dev/null || fail "get by shown path failed"
  kb "$home" get "${home%/home}/user/playbooks/release.md" >/dev/null || fail "get by absolute path failed"
  expect_code 1 "$(kb "$home" get no-such-doc >/dev/null 2>&1; echo $?)" "get of an unknown doc"
  kb "$home" stale >/dev/null || fail "stale failed"
  assert_equals "$before" "$(source_digest "$home")" "a command changed a source file"
  printf '\nA new escrow rule applies to retainers.\n' >> "$home/data/kb/ops/bank-feeds.md"
  out=$(kb "$home" search escrow) || fail "search after an edit exited non-zero"
  assert_contains "$out" "ops-bank-feeds | ops | 2001-02-04 | data/kb/ops/bank-feeds.md:8 | A new escrow rule applies to retainers." \
    "an edited source must be re-indexed on the next query without running index"
  expect_code 2 "$(kb "$home" search '!!' >/dev/null 2>&1; echo $?)" "search without a word"
  pass "index, get and lazy re-indexing honor FM_HOME and never modify sources"
}

fm_test_run \
  test_search_ranks_reordered_multiword_hits_first \
  test_archived_and_superseded_are_excluded_by_default \
  test_stale_lists_old_and_undated_active_docs \
  test_malformed_frontmatter_is_indexed_without_crashing \
  test_corrupt_index_is_rebuilt_automatically \
  test_index_get_and_lazy_sync_never_touch_sources
