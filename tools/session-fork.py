#!/usr/bin/env python3
"""Export one prefix of one Enchiridion session from an offline backup copy.

The copy is opened mode=ro&immutable=1, which takes no locks and creates no
files, so it must not change while this runs. Kept rows are neutral JSONL with
per-record provenance. Dry run by default; nothing is ever imported.
"""

import argparse
import json
import os
import sqlite3
import sys
import urllib.parse
from collections import Counter

PROG = "session-fork"
USAGE = "Usage: session-fork [flags] DB"
WARNING = (
    "warning: `memory import` refuses source.kind codex-rollout and "
    "enchiridion-episodes. Use tools/conversation-quarantine.py, which "
    "archives these records separately and gives them no authority."
)
MAX_RECORDS, MAX_BODY_CHARS, MAX_EXCLUDES = 5000, 20000, 64
SIDECARS = ("-wal", "-shm", "-journal")


class UsageError(Exception):
    """Bad input on the command line."""


def open_backup(path):
    """Open PATH read-only and return (connection, problem)."""
    if not os.path.isfile(path):
        return None, "no such file: %s" % path
    home = os.environ.get("ENCHIRIDION_HOME") or os.getcwd()
    if os.path.realpath(path) == os.path.realpath(
            os.path.join(home, "agents", "default", "memory.db")):
        return None, ("%s looks like the default live store; pass a copy made "
                      "with sqlite3 '.backup'" % path)
    stuck = [s for s in SIDECARS if os.path.exists(path + s)]
    if stuck:
        return None, ("%s has a %s sidecar, so it is not a standalone copy"
                      % (path, stuck[0][1:]))
    try:
        connection = sqlite3.connect("file:%s?mode=ro&immutable=1" % (
            urllib.parse.quote(os.path.abspath(path), safe="/")), uri=True)
    except sqlite3.Error as error:
        return None, "cannot open %s read-only: %s" % (path, error)
    connection.text_factory = bytes
    connection.execute("PRAGMA query_only = ON")
    return connection, None


class Fork:
    """Select one session prefix and count what it keeps and drops."""

    def __init__(self, label, session, up_to, excluded=()):
        self.label, self.session, self.up_to = label, session, up_to
        self.excluded = set(excluded)
        self.seen = self.exported = 0
        self.dropped, self.roles = Counter(), Counter()
        self.later_rows, self.limit_reached = 0, False

    def check(self, connection):
        """Return why the selection is impossible, or None."""
        found, exact, later = connection.execute(
            "SELECT COUNT(*), SUM(id = ?), SUM(id > ?) FROM episodes"
            " WHERE session = ?",
            (self.up_to, self.up_to, self.session)).fetchone()
        self.later_rows = later or 0
        if not found:
            return "no transcript rows for session %s" % self.session
        return None if exact else "episode %d is not in session %s" % (
            self.up_to, self.session)

    def rows(self, connection):
        """Yield records in episode order, counting the rows it drops."""
        query = ("SELECT id, role, body, ts, channel, provenance, authority,"
                 " final_p FROM episodes WHERE session = ? AND id <= ?"
                 " ORDER BY id")
        for row in connection.execute(query, (self.session, self.up_to)):
            self.seen += 1
            identifier, role, body, ts, channel, provenance, authority, \
                final = row
            try:
                role, body = role.decode().lower(), body.decode()
                channel, provenance = channel.decode(), provenance.decode()
            except UnicodeDecodeError:
                self.dropped["unreadable"] += 1
                continue
            if identifier in self.excluded:
                reason = "excluded"
            elif role not in ("user", "assistant"):
                reason = "memory" if role == "memory" else "role " + role
            elif role == "assistant" and final == 0:
                reason = "tool round"  # 0 marks an intermediate tool round
            elif channel == "sleep":
                reason = "sleep"
            elif not body.strip():
                reason = "empty"
            else:
                reason = None if len(body) <= MAX_BODY_CHARS else "oversize"
            if reason:
                self.dropped[reason] += 1
                continue
            if self.exported >= MAX_RECORDS:
                self.limit_reached = True
                return
            record = {"session": self.session, "role": role, "body": body}
            if isinstance(ts, int) and ts > 0:
                record["ts"] = ts
            # NULL final_p is a final answer written before the column existed.
            record["source"] = {
                "kind": "enchiridion-episodes", "file": self.label,
                "episode_id": identifier, "channel": channel, "final_p": final,
                "stored_provenance": provenance, "stored_authority": authority}
            self.roles[role] += 1
            self.exported += 1
            yield record


HELP = """%s

Export one session prefix from an Enchiridion SQLite backup, offline. Dry run
by default.

Options:
  --session ID           transcript session to read (required)
  --up-to ID             keep episodes up to and including ID (required)
  --exclude ID[,ID...]   suppress these ids (repeatable, at most %d)
  --export               write neutral JSONL to stdout
  --help                 show this help

Immutable input: a standalone copy, made with sqlite3 '.backup', that must not
change while this runs. Exits 2 on bad input, 1 on a missing session or
boundary.
""" % (USAGE, MAX_EXCLUDES)


def parse_args(argv):
    """Parse ARGV with the flags this tool accepts."""
    parser = argparse.ArgumentParser(prog=PROG, add_help=False,
                                     allow_abbrev=False)
    parser.error = lambda message: (_ for _ in ()).throw(UsageError(message))
    parser.add_argument("--session")
    parser.add_argument("--up-to", type=int)
    parser.add_argument("--exclude", action="append", default=[])
    parser.add_argument("--export", action="store_true")
    parser.add_argument("db", nargs="?")
    options = parser.parse_args(argv)
    if not (options.session or "").strip():
        raise UsageError("--session is required")
    if options.up_to is None:
        raise UsageError("--up-to is required")
    try:
        options.excluded = {int(part) for value in options.exclude
                            for part in value.split(",")}
    except ValueError:
        raise UsageError("--exclude takes integer episode ids")
    if min(options.excluded | {options.up_to}) <= 0:
        raise UsageError("episode ids must be positive")
    if len(options.excluded) > MAX_EXCLUDES:
        raise UsageError("--exclude takes at most %d ids" % MAX_EXCLUDES)
    if not options.db:
        raise UsageError("no database given")
    return options


def fail(message):
    """Report MESSAGE, the usage, and return exit status 2."""
    print("%s: %s" % (PROG, message), file=sys.stderr)
    print("", file=sys.stderr)
    print(USAGE, file=sys.stderr)
    return 2


def main(argv=None):
    """Run the exporter and return its exit status."""
    argv = sys.argv[1:] if argv is None else argv
    if "--help" in argv:
        print(HELP)
        return 0
    try:
        options = parse_args(argv)
    except UsageError as error:
        return fail(str(error))
    connection, problem = open_backup(options.db)
    if problem:
        return fail(problem)
    fork = Fork(options.db, options.session, options.up_to, options.excluded)
    try:
        problem = fork.check(connection)
        if problem:
            print("%s: %s" % (PROG, problem), file=sys.stderr)
            return 1
        if options.export:
            for record in fork.rows(connection):
                print(json.dumps(record, ensure_ascii=False,
                                 separators=(",", ":")), flush=True)
            print("%s: wrote %d record(s)" % (PROG, fork.exported),
                  file=sys.stderr)
            print(WARNING, file=sys.stderr)
            return 0
        for _ in fork.rows(connection):
            pass
        dropped = ", ".join("%s %d" % pair for pair in
                            sorted(fork.dropped.items())) or "none"
        print("%s: dry run, no records written" % PROG)
        print("  session   %s  boundary  episode %d (inclusive)" %
              (fork.session, fork.up_to))
        print("  range     %d rows read, %d later, excluded %s%s" %
              (fork.seen, fork.later_rows,
               ", ".join(map(str, sorted(fork.excluded))) or "none",
               ", cap reached" if fork.limit_reached else ""))
        print("  records   %d (user %d, assistant %d), dropped %s" %
              (fork.exported, fork.roles["user"], fork.roles["assistant"],
               dropped))
        print("")
        print(WARNING)
        return 0
    except BrokenPipeError:
        return 1
    except sqlite3.Error as error:
        return fail("cannot read %s: %s" % (options.db, error))
    finally:
        connection.close()


if __name__ == "__main__":
    sys.exit(main())
