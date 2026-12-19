#!/usr/bin/env python3
"""fm-kb.py - ranked search over the fleet knowledge base of plain dated Markdown.

Usage:
  fm-kb.py search "<query>" [--domain <prefix>] [--include-archived] [--limit 8]
  fm-kb.py get <id-or-path>
  fm-kb.py stale [--days 30] [--domain <prefix>]
  fm-kb.py index

Sources are read-only: $FM_HOME/data/kb/**/*.md and, when present, ~/playbooks/*.md.
FM_HOME defaults to this checkout's root.
A source may open with a block between two `---` lines of `key: value` pairs;
id, domain, updated (YYYY-MM-DD), status (active, archived or superseded) and tags are read.
A missing or malformed block still indexes the file, with id = file name stem,
domain "-" (or "playbook" under ~/playbooks), updated "unknown" and status active.

$FM_HOME/state/.kb-index.sqlite (mode 0600, WAL, busy_timeout 5000) is a disposable cache:
every command rebuilds it when any source's (path, mtime_ns, size) changes,
a corrupt index is deleted and rebuilt, and `index` rebuilds it from scratch.

search ranks docs holding any query word by FTS5 bm25() and prints
`id | domain | updated | path:line | snippet`, skipping archived and superseded
docs unless --include-archived. get prints one doc under a freshness line.
stale lists active docs whose updated date is older than --days or missing.
Exit 0 on success, 1 when get finds no single doc or the index is unusable,
and 2 on invalid arguments.
"""
import argparse
import datetime
import hashlib
import os
import re
import sqlite3
import sys
from pathlib import Path

HOME = Path(os.environ.get("FM_HOME") or Path(__file__).resolve().parent.parent)
KB, PLAYBOOKS, DB = HOME / "data" / "kb", Path.home() / "playbooks", HOME / "state" / ".kb-index.sqlite"
ACTIVE = "status NOT IN ('archived', 'superseded')"
SCHEMA = "id, tags, body, path UNINDEXED, abspath UNINDEXED, domain UNINDEXED, updated UNINDEXED, status UNINDEXED, start UNINDEXED"


def sources():
    """(shown path, path, mtime_ns, size) for every stat-able source, in a stable order."""
    found = []
    for root, dirs, files in os.walk(KB):
        dirs.sort()
        found += [(str(Path(root, n).relative_to(HOME)), Path(root, n)) for n in sorted(files) if n.endswith(".md")]
    if PLAYBOOKS.is_dir():
        found += [("~/playbooks/" + p.name, p) for p in sorted(PLAYBOOKS.glob("*.md"))]
    out = []
    for shown, path in found:
        try:
            st = path.stat()
            out.append((shown, path, st.st_mtime_ns, st.st_size))
        except OSError:
            pass
    return out


def frontmatter(lines):
    """(fields, lines before the body); an unclosed or absent block yields ({}, 0)."""
    if lines[0].strip() == "---":
        for end in range(1, min(len(lines), 80)):
            if lines[end].strip() == "---":
                pairs = (line.partition(":") for line in lines[1:end])
                return {k.strip().lower(): v.strip().strip("'\"") for k, sep, v in pairs if sep and k.strip()}, end + 1
    return {}, 0


def day(value):
    try:
        return datetime.date.fromisoformat(value).isoformat() if re.fullmatch(r"\d{4}-\d{2}-\d{2}", value) else "unknown"
    except ValueError:
        return "unknown"


def connect(force):
    con = sqlite3.connect(str(DB), timeout=5, isolation_level=None)
    try:
        con.execute("PRAGMA busy_timeout=5000")
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT)")
        con.execute(f"CREATE VIRTUAL TABLE IF NOT EXISTS docs USING fts5({SCHEMA}, tokenize='porter unicode61')")
        stats = sources()
        sig = hashlib.sha256((SCHEMA + "".join(f"\n{s}\t{m}\t{z}" for s, _, m, z in stats)).encode()).hexdigest()
        if force or con.execute("SELECT value FROM meta WHERE key = 'sig'").fetchone() != (sig,):
            con.execute("BEGIN IMMEDIATE")
            con.execute("DELETE FROM docs")
            for shown, path, _, _ in stats:
                try:
                    lines = path.read_text(encoding="utf-8", errors="replace").lstrip("\ufeff").split("\n")
                except OSError:
                    continue
                f, start = frontmatter(lines)
                con.execute("INSERT INTO docs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", (
                    f.get("id") or path.stem, f.get("tags", ""), "\n".join(lines[start:]), shown, str(path.resolve()),
                    f.get("domain") or ("playbook" if shown.startswith("~/") else "-"), day(f.get("updated", "")),
                    (f.get("status") or "active").lower(), start))
            con.execute("INSERT OR REPLACE INTO meta VALUES ('sig', ?)", (sig,))
            con.execute("COMMIT")
        return con
    except BaseException:
        con.close()
        raise


def in_domain(sql, params, prefix):
    if not prefix:
        return sql
    params += [len(prefix), prefix]
    return sql + " AND substr(domain, 1, ?) = ?"


def search(con, args):
    words = re.findall(r"\w+", args.query.lower())
    params = [" OR ".join(f'"{w}"' for w in words)]
    sql = "SELECT id, domain, updated, path, start, body FROM docs WHERE docs MATCH ?" + ("" if args.include_archived else f" AND {ACTIVE}")
    out = []
    for doc, domain, updated, path, start, body in con.execute(in_domain(sql, params, args.domain) + " ORDER BY bm25(docs), path LIMIT ?", params + [args.limit]):
        lines = body.split("\n")
        hits = [sum(w in line.lower() for w in words) for line in lines]
        best = hits.index(max(hits)) if max(hits) else next((i for i, line in enumerate(lines) if line.strip()), 0)
        out.append(f"{doc} | {domain} | {updated} | {path}:{start + best + 1} | {' '.join(lines[best].split())[:120]}")
    if not out:
        print("fm-kb: no matches", file=sys.stderr)
    return out


def get(con, args):
    rows = con.execute("SELECT id, domain, updated, status, path, abspath FROM docs WHERE ? IN (id, path, abspath) OR abspath = ? ORDER BY path",
                       (args.target, str(Path(args.target).expanduser().resolve()))).fetchall()
    if len(rows) != 1:
        print(f"fm-kb: {len(rows)} docs match {args.target}" + "".join(f"\n  {r[4]}" for r in rows), file=sys.stderr)
        return None
    doc, domain, updated, status, path, abspath = rows[0]
    age = "" if updated == "unknown" else f" ({(datetime.date.today() - datetime.date.fromisoformat(updated)).days} days ago)"
    try:
        text = Path(abspath).read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        print(f"fm-kb: cannot read {path}: {exc.strerror}", file=sys.stderr)
        return None
    return [f"id: {doc} | domain: {domain} | updated: {updated}{age} | status: {status} | path: {path}", text.rstrip("\n")]


def stale(con, args):
    params = [(datetime.date.today() - datetime.timedelta(days=args.days)).isoformat()]
    sql = in_domain(f"SELECT id, domain, updated, path FROM docs WHERE {ACTIVE} AND (updated = 'unknown' OR updated < ?)", params, args.domain)
    return [" | ".join(row) for row in con.execute(sql + " ORDER BY updated = 'unknown' DESC, updated, path", params)]


def index(con, args):
    return [f"fm-kb: indexed {con.execute('SELECT count(*) FROM docs').fetchone()[0]} docs into {DB.relative_to(HOME)}"]


def drop():
    for suffix in ("", "-wal", "-shm"):
        try:
            os.remove(str(DB) + suffix)
        except OSError:
            pass


def main():
    parser = argparse.ArgumentParser(prog="fm-kb.py", description="Search the fleet knowledge base of plain dated Markdown.")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("search", help="ranked search citing updated date and path:line")
    p.add_argument("query")
    p.add_argument("--domain")
    p.add_argument("--include-archived", action="store_true")
    p.add_argument("--limit", type=int, default=8)
    sub.add_parser("get", help="print one doc with its freshness").add_argument("target", metavar="id-or-path")
    p = sub.add_parser("stale", help="list active docs older than --days or undated")
    p.add_argument("--days", type=int, default=30)
    p.add_argument("--domain")
    sub.add_parser("index", help="rebuild the disposable index from scratch")
    args = parser.parse_args()
    if args.cmd == "search" and (not re.search(r"\w", args.query) or args.limit < 1):
        parser.error("search needs a query with a word and --limit of at least 1")
    if args.cmd == "stale" and args.days < 0:
        parser.error("--days must be zero or more")
    os.umask(0o077)
    if args.cmd == "index":
        drop()
    for attempt in (1, 2):
        try:
            DB.parent.mkdir(parents=True, exist_ok=True)
            con = connect(args.cmd == "index")
            try:
                out = globals()[args.cmd](con, args)
            finally:
                con.close()
            break
        except OSError as exc:
            print(f"fm-kb: cannot use {DB.parent}: {exc.strerror}", file=sys.stderr)
            return 1
        except sqlite3.DatabaseError as exc:
            if attempt == 2 or (isinstance(exc, sqlite3.OperationalError) and "lock" in str(exc)):
                print(f"fm-kb: cannot use {DB}: {exc}", file=sys.stderr)
                return 1
            drop()
    if out:
        print("\n".join(out))
    return 0 if out is not None else 1


if __name__ == "__main__":
    sys.exit(main())
