#!/usr/bin/env python3
"""Tests for tools/session-fork.py. All fixtures are synthetic and offline."""

import contextlib
import importlib.util
import io
import json
import os
import pathlib
import sqlite3
import tempfile
import unittest
from unittest import mock

MODULE_PATH = pathlib.Path(__file__).with_name("session-fork.py")
SPEC = importlib.util.spec_from_file_location("session_fork", MODULE_PATH)
TOOL = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(TOOL)

SESSION = "0123456789ABCDEF0123456789ABCDEF"
OTHER = "FEDCBA9876543210FEDCBA9876543210"

SCHEMA = """
CREATE TABLE episodes (
  id            INTEGER PRIMARY KEY AUTOINCREMENT,
  session       TEXT    NOT NULL,
  role          TEXT    NOT NULL,
  body          TEXT    NOT NULL,
  model         TEXT    NOT NULL DEFAULT '',
  ts            INTEGER NOT NULL,
  event_ts      INTEGER,
  channel       TEXT    NOT NULL DEFAULT 'cli',
  provenance    TEXT    NOT NULL DEFAULT 'untrusted',
  origin        TEXT    NOT NULL DEFAULT '',
  authority     INTEGER NOT NULL DEFAULT 1,
  cue_type      TEXT    NOT NULL DEFAULT 'episodic',
  depth         INTEGER NOT NULL DEFAULT 0,
  span          TEXT    NOT NULL DEFAULT '',
  final_p       INTEGER);
CREATE TABLE summaries (id INTEGER PRIMARY KEY AUTOINCREMENT,
                        body TEXT NOT NULL);
"""

COLUMNS = ("id, session, role, body, ts, channel, model, provenance, authority,"
           " final_p")


def episode(identifier, role, body, ts=1000, session=SESSION, channel="cli",
            final=None, provenance=None, authority=None):
    """Return one episodes row for the fixture database."""
    if provenance is None:
        provenance = {"user": "owner", "assistant": "agent"}.get(role, "untrusted")
    if authority is None:
        authority = {"user": 5, "assistant": 3}.get(role, 1)
    return (identifier, session, role, body, ts, channel, "", provenance,
            authority, final)


class SessionForkTest(unittest.TestCase):
    """Exercise the exporter through its CLI and its selection function."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.dir = self.temp.name
        self.addCleanup(self.temp.cleanup)

    def store(self, rows, name="backup.db"):
        """Write ROWS into a fresh fixture database and return its path."""
        path = os.path.join(self.dir, name)
        connection = sqlite3.connect(path)
        connection.executescript(SCHEMA)
        connection.execute("PRAGMA journal_mode = WAL")
        connection.executemany(
            "INSERT INTO episodes (%s) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
            % COLUMNS, rows)
        connection.execute(
            "INSERT INTO summaries (body) VALUES ('a derived summary')")
        connection.commit()
        connection.close()
        return path

    def base_rows(self):
        """Return the fixture transcript used by most tests."""
        return [
            episode(1, "user", "where is the deploy key"),
            episode(2, "assistant", "calling a tool", ts=1001, final=0),
            episode(3, "tool", "tool output", ts=1002),
            episode(4, "assistant", "in the vault", ts=1003, final=1),
            episode(5, "memory", "a saved memory", ts=1004),
            episode(6, "user", "night reflection prompt", ts=1005,
                    channel="sleep"),
            episode(7, "user", "another session", ts=1006, session=OTHER),
            episode(8, "user", "after the cut", ts=1007),
            episode(9, "assistant", "legacy answer", ts=1008),
        ]

    def select(self, path, up_to=6, excluded=()):
        """Return the exported records and the finished Fork for PATH."""
        connection, problem = TOOL.open_backup(path)
        self.assertIsNone(problem)
        try:
            fork = TOOL.Fork(path, SESSION, up_to, excluded)
            self.assertIsNone(fork.check(connection))
            return list(fork.rows(connection)), fork
        finally:
            connection.close()

    def run_cli(self, *args):
        """Run main(ARGS) and return the exit status, stdout, and stderr."""
        out = io.StringIO()
        err = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = TOOL.main(list(args))
        return status, out.getvalue(), err.getvalue()

    def export_of(self, *args):
        """Run the CLI with --export and return the parsed records."""
        status, out, err = self.run_cli(*args, "--export")
        self.assertEqual(0, status, err)
        return [json.loads(line) for line in out.splitlines() if line.strip()]

    def test_a_wal_backup_is_read_without_creating_sidecars(self):
        # Fixtures are WAL-mode: a mode=ro open would create -shm and -wal.
        path = self.store(self.base_rows())
        self.select(path)
        self.run_cli(path, "--session", SESSION, "--up-to", "6")
        for suffix in ("-wal", "-shm", "-journal"):
            self.assertFalse(os.path.exists(path + suffix), suffix)

    def test_dry_run_counts_the_selection_and_writes_no_records(self):
        path = self.store(self.base_rows())
        status, out, err = self.run_cli(path, "--session", SESSION, "--up-to", "6")
        self.assertEqual(0, status)
        self.assertEqual("", err)
        self.assertIn("dry run", out)
        self.assertIn("records   2 (user 1, assistant 1)", out)
        self.assertNotIn('{"session"', out)
        self.assertNotIn("a saved memory", out)
        self.assertNotIn("a derived summary", out)
        self.assertIn("codex-rollout", out)

    def test_user_turns_and_final_assistant_replies_are_kept(self):
        path = self.store(self.base_rows())
        records, fork = self.select(path)
        self.assertEqual([1, 4],
                         [record["source"]["episode_id"] for record in records])
        self.assertEqual(2, fork.exported)
        self.assertEqual({"user": 1, "assistant": 1}, dict(fork.roles))

    def test_tool_rounds_memory_sleep_and_tool_role_are_counted(self):
        path = self.store(self.base_rows())
        records, fork = self.select(path)
        self.assertEqual(6, fork.seen)
        self.assertEqual({"tool round": 1, "memory": 1, "role tool": 1,
                          "sleep": 1}, dict(fork.dropped))
        self.assertEqual(2, len(records))

    def test_records_carry_labelled_source_metadata(self):
        path = self.store(self.base_rows())
        records, _ = self.select(path)
        first = records[0]
        self.assertEqual(SESSION, first["session"])
        self.assertEqual("user", first["role"])
        self.assertEqual("where is the deploy key", first["body"])
        self.assertEqual(1000, first["ts"])
        source = first["source"]
        self.assertEqual("enchiridion-episodes", source["kind"])
        self.assertEqual(path, source["file"])
        self.assertEqual(1, source["episode_id"])
        self.assertEqual("cli", source["channel"])
        self.assertEqual("owner", source["stored_provenance"])
        self.assertEqual(5, source["stored_authority"])
        self.assertIsNone(source["final_p"])
        self.assertEqual(1, records[1]["source"]["final_p"])

    def test_export_keeps_the_import_refusal_marker(self):
        path = self.store(self.base_rows())
        records = self.export_of(path, "--session", SESSION, "--up-to", "6")
        self.assertEqual({"enchiridion-episodes"},
                         {record["source"]["kind"] for record in records})

    def test_boundary_is_inclusive_and_later_rows_are_counted(self):
        path = self.store(self.base_rows())
        records, fork = self.select(path, up_to=4)
        self.assertEqual([1, 4],
                         [record["source"]["episode_id"] for record in records])
        self.assertEqual(4, fork.seen)
        self.assertEqual(4, fork.later_rows)

    def test_legacy_null_final_answer_is_kept(self):
        path = self.store(self.base_rows())
        records, fork = self.select(path, up_to=9)
        self.assertEqual([1, 4, 8, 9],
                         [record["source"]["episode_id"] for record in records])
        self.assertEqual(1, fork.dropped["tool round"])

    def test_excluded_ids_are_suppressed_and_counted(self):
        path = self.store(self.base_rows())
        records, fork = self.select(path, up_to=9, excluded=[4, 6])
        self.assertEqual([1, 8, 9],
                         [record["source"]["episode_id"] for record in records])
        self.assertEqual(2, fork.dropped["excluded"])

    def test_excluded_id_outside_the_session_is_ignored(self):
        path = self.store(self.base_rows())
        _, fork = self.select(path, excluded=[99])
        self.assertEqual(0, fork.dropped["excluded"])
        self.assertEqual(6, fork.seen)

    def test_record_cap_stops_the_scan(self):
        path = self.store(self.base_rows())
        with mock.patch.object(TOOL, "MAX_RECORDS", 1):
            records, fork = self.select(path, up_to=9)
        self.assertEqual(1, len(records))
        self.assertTrue(fork.limit_reached)
        with mock.patch.object(TOOL, "MAX_RECORDS", 1):
            status, out, err = self.run_cli(path, "--session", SESSION,
                                            "--up-to", "9")
        self.assertEqual(0, status)
        self.assertIn("cap reached", out)

    def test_record_cap_does_not_claim_a_dropped_row_was_truncated(self):
        path = self.store([episode(1, "user", "first"),
                           episode(2, "assistant", "second", final=1),
                           episode(3, "tool", "dropped tool output")])
        connection, problem = TOOL.open_backup(path)
        self.assertIsNone(problem)
        try:
            fork = TOOL.Fork(path, SESSION, 3)
            with mock.patch.object(TOOL, "MAX_RECORDS", 2):
                records = list(fork.rows(connection))
        finally:
            connection.close()
        self.assertEqual(2, len(records))
        self.assertFalse(fork.limit_reached)
        self.assertEqual({"role tool": 1}, dict(fork.dropped))

    def test_body_cap_drops_whole_rows(self):
        rows = self.base_rows() + [episode(10, "assistant", "x" * 400,
                                          ts=1010, final=1)]
        path = self.store(rows)
        with mock.patch.object(TOOL, "MAX_BODY_CHARS", 100):
            records, fork = self.select(path, up_to=10)
        self.assertEqual(1, fork.dropped["oversize"])
        self.assertEqual([1, 4, 8, 9],
                         [record["source"]["episode_id"] for record in records])

    def test_blank_bodies_are_dropped(self):
        rows = self.base_rows() + [episode(10, "user", "  \n ", ts=1010)]
        path = self.store(rows)
        _, fork = self.select(path, up_to=10)
        self.assertEqual(1, fork.dropped["empty"])

    def test_chronology_follows_episode_ids(self):
        rows = [episode(1, "user", "first", ts=2000),
                episode(2, "assistant", "second", ts=1000, final=1),
                episode(3, "user", "third", ts=3000)]
        path = self.store(rows)
        records, _ = self.select(path, up_to=3)
        self.assertEqual(["first", "second", "third"],
                         [record["body"] for record in records])

    def test_undecodable_body_is_counted_and_skipped(self):
        path = self.store(self.base_rows() + [episode(10, "user", b"\xff",
                                                      ts=1010)])
        _, fork = self.select(path, up_to=10)
        self.assertEqual(1, fork.dropped["unreadable"])

    def test_unusable_timestamp_is_omitted(self):
        path = self.store(self.base_rows() + [episode(10, "user", "timeless",
                                                      ts=0)])
        records, _ = self.select(path, up_to=10)
        self.assertNotIn("ts", records[-1])

    def test_unknown_session_exits_one(self):
        path = self.store(self.base_rows())
        status, out, err = self.run_cli(path, "--session", "NOPE", "--up-to", "6")
        self.assertEqual(1, status)
        self.assertEqual("", out)
        self.assertIn("no transcript rows", err)
        self.assertNotIn(TOOL.USAGE, err)

    def test_boundary_outside_the_session_exits_one(self):
        path = self.store(self.base_rows())
        status, out, err = self.run_cli(path, "--session", SESSION, "--up-to", "7")
        self.assertEqual(1, status)
        self.assertIn("episode 7 is not in session", err)

    def test_export_stdout_carries_only_records(self):
        path = self.store(self.base_rows())
        status, out, err = self.run_cli(path, "--session", SESSION,
                                        "--up-to", "6", "--export")
        self.assertEqual(0, status)
        self.assertEqual(2, len(out.splitlines()))
        self.assertIn("wrote 2 record(s)", err)
        self.assertIn("quarantine", err)
        self.assertNotIn("quarantine", out)

    def test_connection_refuses_writes(self):
        path = self.store(self.base_rows())
        connection, problem = TOOL.open_backup(path)
        self.assertIsNone(problem)
        try:
            for statement in ("DELETE FROM episodes",
                              "INSERT INTO episodes (session, role, body, ts)"
                              " VALUES ('x', 'user', 'y', 1)"):
                with self.assertRaises(sqlite3.Error):
                    connection.execute(statement)
        finally:
            connection.close()

    def test_the_backup_is_unchanged_after_a_run(self):
        path = self.store(self.base_rows())
        before = pathlib.Path(path).read_bytes()
        self.export_of(path, "--session", SESSION, "--up-to", "6")
        self.assertEqual(before, pathlib.Path(path).read_bytes())

    def test_a_sidecar_is_refused(self):
        path = self.store(self.base_rows())
        pathlib.Path(path + "-wal").write_bytes(b"")
        status, out, err = self.run_cli(path, "--session", SESSION, "--up-to", "6")
        self.assertEqual(2, status)
        self.assertIn("not a standalone copy", err)

    def test_the_default_live_store_is_refused(self):
        home = os.path.join(self.dir, "home")
        os.makedirs(os.path.join(home, "agents", "default"))
        path = os.path.join(home, "agents", "default", "memory.db")
        connection = sqlite3.connect(path)
        connection.executescript(SCHEMA)
        connection.commit()
        connection.close()
        previous = os.environ.get("ENCHIRIDION_HOME")
        os.environ["ENCHIRIDION_HOME"] = home
        try:
            status, out, err = self.run_cli(path, "--session", SESSION,
                                            "--up-to", "6")
        finally:
            if previous is None:
                del os.environ["ENCHIRIDION_HOME"]
            else:
                os.environ["ENCHIRIDION_HOME"] = previous
        self.assertEqual(2, status)
        self.assertIn("default live store", err)

    def test_the_default_live_store_is_refused_without_home_variable(self):
        home = pathlib.Path(self.dir)
        directory = home / "agents" / "default"
        directory.mkdir(parents=True)
        path = directory / "memory.db"
        connection = sqlite3.connect(path)
        connection.executescript(SCHEMA)
        connection.close()
        previous = os.getcwd()
        try:
            os.chdir(home)
            with mock.patch.dict(os.environ, {"ENCHIRIDION_HOME": ""}):
                opened, problem = TOOL.open_backup(str(path))
        finally:
            os.chdir(previous)
        self.assertIsNone(opened)
        self.assertIn("default live store", problem)

    def test_a_file_that_is_not_a_database_is_refused(self):
        path = os.path.join(self.dir, "notes.db")
        pathlib.Path(path).write_bytes(b"not a database")
        status, out, err = self.run_cli(path, "--session", SESSION, "--up-to", "1")
        self.assertEqual(2, status)
        self.assertIn("cannot read", err)

    def test_missing_database_file_exits_two(self):
        status, out, err = self.run_cli(os.path.join(self.dir, "absent.db"),
                                        "--session", SESSION, "--up-to", "1")
        self.assertEqual(2, status)
        self.assertIn("no such file", err)
        self.assertIn(TOOL.USAGE, err)

    def test_arguments_are_required_and_checked(self):
        path = self.store(self.base_rows())
        for args, expected in (
                ((), "--session"),
                (("--session", SESSION), "--up-to"),
                (("--session", SESSION, "--up-to", "0"), "must be positive"),
                (("--session", SESSION, "--up-to", "6", "--exclude", "0"),
                 "must be positive"),
                (("--session", SESSION, "--up-to", "6", "--exclude", "1,,2"),
                 "integer episode ids"),
                (("--session", SESSION, "--up-to", "6", "--exclude", "x"),
                 "integer episode ids"),
                (("--session", SESSION, "--up-to", "6", "--nope"), "unrecognized"),
        ):
            status, out, err = self.run_cli(*(args + (path,)))
            self.assertEqual(2, status, args)
            self.assertIn(expected, err, args)
            self.assertIn(TOOL.USAGE, err, args)

    def test_a_blank_session_is_refused(self):
        path = self.store(self.base_rows())
        status, out, err = self.run_cli(path, "--session", "  ", "--up-to", "1")
        self.assertEqual(2, status)
        self.assertIn("--session is required", err)

    def test_exclude_count_is_bounded(self):
        path = self.store(self.base_rows())
        too_many = ",".join(str(number) for number in range(1, TOOL.MAX_EXCLUDES + 2))
        status, out, err = self.run_cli(path, "--session", SESSION,
                                        "--up-to", "9", "--exclude", too_many)
        self.assertEqual(2, status)
        self.assertIn("at most %d ids" % TOOL.MAX_EXCLUDES, err)

    def test_help_prints_usage_and_options(self):
        status, out, err = self.run_cli("--help")
        self.assertEqual(0, status)
        self.assertIn(TOOL.USAGE, out)
        self.assertIn("Options:", out)
        self.assertIn("Immutable input", out)


if __name__ == "__main__":
    unittest.main(verbosity=2)
