#!/usr/bin/env python3
"""Validate conversation exports or keep them in a separate SQLite archive."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile


KINDS = {"codex-rollout": "line", "enchiridion-episodes": "episode_id"}
MAX_LINE = 1 << 20
MAX_INPUT = 64 << 20
MAX_RECORDS = 5000
SCHEMA = """
CREATE TABLE quarantined_turns (
    id INTEGER PRIMARY KEY,
    source_kind TEXT NOT NULL,
    source_file TEXT NOT NULL,
    source_row INTEGER NOT NULL,
    content_digest TEXT NOT NULL,
    session TEXT NOT NULL,
    role TEXT NOT NULL CHECK (role IN ('user', 'assistant')),
    body TEXT NOT NULL,
    ts INTEGER,
    source TEXT NOT NULL,
    UNIQUE (source_kind, source_file, source_row, content_digest)
)
"""


def valid_text(value, limit):
    if not isinstance(value, str) or not 0 < len(value) <= limit or not value.strip():
        return False
    value.encode("utf-8")
    return True


def parse_record(raw):
    row = json.loads(raw)
    if not isinstance(row, dict) or not isinstance(row.get("source"), dict):
        raise ValueError("missing conversation source")
    source = row["source"]
    kind, name = source.get("kind"), source.get("file")
    key = KINDS.get(kind) if isinstance(kind, str) else None
    identifier = source.get(key)
    if not key or not valid_text(name, 4096) or type(identifier) is not int or not 0 < identifier < 2**63:
        raise ValueError("invalid source kind, file, or row ID")
    session, role, text, ts = (row.get(k) for k in ("session", "role", "body", "ts"))
    if not valid_text(session, 4096) or role not in ("user", "assistant") or not valid_text(text, 20000):
        raise ValueError("invalid session, role, or text")
    if ts is not None and (type(ts) is not int or not -(2**63) <= ts < 2**63):
        raise ValueError("invalid timestamp")
    source_json = json.dumps(source, ensure_ascii=True, sort_keys=True, allow_nan=False,
                             separators=(",", ":"))
    content = json.dumps([session, role, text, ts, source_json], ensure_ascii=True,
                         allow_nan=False, separators=(",", ":"))
    digest = hashlib.sha256(content.encode("ascii")).hexdigest()
    return kind, name, identifier, digest, session, role, text, ts, source_json


def records(paths):
    total = 0
    count = 0
    for path in paths:
        with path.open("rb") as stream:
            for number, raw in enumerate(iter(lambda: stream.readline(MAX_LINE + 1), b""), 1):
                total += len(raw)
                if len(raw) > MAX_LINE or total > MAX_INPUT:
                    raise ValueError(f"{path}:{number}: input limit exceeded")
                if not raw.strip():
                    continue
                count += 1
                if count > MAX_RECORDS:
                    raise ValueError(f"{path}:{number}: record limit exceeded")
                try:
                    yield parse_record(raw)
                except (ValueError, RecursionError) as error:
                    raise ValueError(f"{path}:{number}: {error}") from error


def apply(paths, output):
    seen = set()
    duplicates = 0
    if output is None:
        for row in records(paths):
            duplicates += row[:4] in seen
            seen.add(row[:4])
        return len(seen), duplicates
    if output.exists() or output.is_symlink():
        raise ValueError("destination already exists")
    fd, temporary = tempfile.mkstemp(prefix=".conversation-quarantine-", dir=output.parent)
    os.close(fd)
    try:
        connection = sqlite3.connect(temporary)
        try:
            with connection:
                connection.execute(SCHEMA)
                for row in records(paths):
                    inserted = connection.execute(
                        "INSERT OR IGNORE INTO quarantined_turns VALUES (NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                        row,
                    ).rowcount
                    duplicates += not inserted
                count = connection.execute("SELECT COUNT(*) FROM quarantined_turns").fetchone()[0]
        finally:
            connection.close()
        os.link(temporary, output)
        return count, duplicates
    finally:
        os.unlink(temporary)


def main():
    parser = argparse.ArgumentParser(prog="conversation-quarantine.py", description=__doc__)
    parser.add_argument("files", nargs="+", type=Path, help="JSONL exports to validate")
    parser.add_argument("--output", type=Path, help="create a new private SQLite archive")
    args = parser.parse_args()
    try:
        count, duplicates = apply(args.files, args.output)
    except (ValueError, OSError, sqlite3.Error) as error:
        print(f"{parser.prog}: {error}", file=sys.stderr)
        return 1
    action = "Archived" if args.output is not None else "Validated"
    print(f"{action} {count} records ({duplicates} duplicate source rows).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
