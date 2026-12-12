#!/usr/bin/env python3
"""Tests for tools/codex-rollout-import.py. All fixtures are synthetic."""

import contextlib
import importlib.util
import io
import json
import os
import pathlib
import shutil
import tempfile
import unittest
from unittest import mock

MODULE = pathlib.Path(__file__).with_name("codex-rollout-import.py")
SPEC = importlib.util.spec_from_file_location("codex_rollout_import", MODULE)
TOOL = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(TOOL)

STAMP = "2025-01-02T03:04:05.000Z"
STAMP_SECONDS = 1735787045


def line(kind, payload, timestamp=STAMP):
    """Return one rollout JSONL line."""
    return json.dumps({"timestamp": timestamp, "type": kind, "payload": payload})


def msg(role, text, timestamp=STAMP, parts=None):
    """Return one response_item message line."""
    if parts is None:
        parts = [{"type": "input_text" if role == "user" else "output_text",
                  "text": text}]
    return line("response_item", {"type": "message", "role": role,
                                  "content": parts}, timestamp)


META = line("session_meta", {"id": "abc"})


class ConverterTest(unittest.TestCase):
    """Exercise the converter through its CLI and its record stream."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)

    def write(self, rows, name="rollout.jsonl", crlf=False):
        """Write ROWS to NAME and return its path."""
        path = os.path.join(self.dir, name)
        end = "\r\n" if crlf else "\n"
        with open(path, "w", encoding="utf-8", newline="") as handle:
            handle.write(end.join(rows) + end)
        return path

    def cli(self, *args):
        """Run main(ARGS) and return its status, stdout, and stderr."""
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = TOOL.main(list(args))
        return status, out.getvalue(), err.getvalue()

    def convert(self, path):
        converter = TOOL.Converter(path)
        with open(path, "rb") as handle:
            list(converter.records(handle))
        return converter

    def test_dry_run_counts_and_skips(self):
        path = self.write([
            META,
            msg("user", "where is the deploy key"),
            line("response_item", {"type": "function_call", "name": "shell"}),
            line("response_item", {"type": "reasoning", "summary": []}),
            msg("developer", "be terse"),
            line("event_msg", {"type": "user_message", "message": "duplicate"}),
            msg("user", "<environment_context>cwd=/tmp</environment_context>"),
            msg("assistant", "in the vault", timestamp="2025-01-02T03:04:10.000Z"),
            "not json",
        ])
        status, out, err = self.cli(path)
        self.assertEqual(0, status)
        self.assertIn("2 turns (user 1, assistant 1)", out)
        for name in ("function_call 1", "reasoning 1", "developer 1",
                     "event_msg 1", "synthetic context 1", "unreadable 1"):
            self.assertIn(name, out)
        self.assertNotIn('{"session"', out)
        self.assertIn("dry run", err)
        self.assertIn("owner provenance", err)

    def test_export_keeps_source_provenance(self):
        path = self.write([
            META,
            msg("user", "where is the deploy key"),
            line("response_item", {"type": "function_call", "name": "shell"}),
            msg("assistant", "in the vault", timestamp="2025-01-02T03:04:10.000Z"),
        ])
        status, out, err = self.cli(path, "--export")
        self.assertEqual(0, status)
        records = [json.loads(row) for row in out.splitlines()]
        self.assertEqual(2, len(records))
        first = records[0]
        self.assertEqual("codex:abc", first["session"])
        self.assertEqual("user", first["role"])
        self.assertEqual("where is the deploy key", first["body"])
        self.assertEqual(STAMP_SECONDS, first["ts"])
        self.assertEqual({"kind": "codex-rollout", "file": path, "line": 2,
                          "session_id": "abc", "timestamp": STAMP},
                         first["source"])
        self.assertIn("2 turns", err)
        self.assertIn("owner provenance", err)
        self.assertNotIn("owner provenance", out)

    def test_text_parts_join_and_utf8_survive(self):
        path = self.write([
            META,
            msg("assistant", "", parts=[{"type": "output_text", "text": "café ☕"},
                                         {"type": "output_text", "text": "second"}])
        ], crlf=True)
        status, out, err = self.cli(path, "--export")
        self.assertEqual(0, status)
        self.assertEqual("café ☕\nsecond", json.loads(out)["body"])

    def test_textless_messages_are_counted(self):
        path = self.write([
            META,
            msg("user", "", parts=[{"type": "input_image", "image_url": "fixture"}]),
            line("response_item", {"type": "message", "role": "user",
                                   "content": "unexpected shape"}),
            msg("assistant", "visible reply"),
        ])
        status, out, err = self.cli(path)
        self.assertEqual(0, status)
        self.assertIn("1 turns (user 0, assistant 1)", out)
        self.assertIn("no text 2", out)

    def test_message_and_line_caps(self):
        long_line = self.write([META, msg("user", "x" * 400)], "long.jsonl")
        with mock.patch.object(TOOL, "MAX_LINE", 200):
            converter = self.convert(long_line)
        self.assertEqual(1, converter.skipped["oversize line"])
        self.assertEqual(0, converter.turns)
        long_message = self.write([META, msg("user", "0123456789")], "message.jsonl")
        with mock.patch.object(TOOL, "MAX_MESSAGE", 5):
            converter = self.convert(long_message)
        self.assertEqual(1, converter.skipped["oversize message"])
        self.assertEqual(0, converter.turns)

    def test_turn_and_byte_caps(self):
        turns = self.write([META, msg("user", "a"), msg("assistant", "b")])
        with mock.patch.object(TOOL, "MAX_TURNS", 1):
            converter = self.convert(turns)
        self.assertEqual(1, converter.turns)
        self.assertTrue(converter.limit_reached)
        many = self.write([META] + [msg("user", "turn %d " % index + "x" * 40)
                                    for index in range(20)], "many.jsonl")
        with mock.patch.object(TOOL, "MAX_BYTES", 200):
            converter = self.convert(many)
        self.assertLess(converter.turns, 20)
        self.assertTrue(converter.limit_reached)

    def test_session_falls_back_and_late_meta_is_ignored(self):
        path = self.write([msg("user", "first"), META, msg("assistant", "second")],
                          "rollout-x.jsonl")
        converter = self.convert(path)
        status, out, err = self.cli(path, "--export")
        self.assertEqual(0, status)
        self.assertEqual(["codex:rollout-x", "codex:rollout-x"],
                         [json.loads(row)["session"] for row in out.splitlines()])
        self.assertIsNone(converter.session_id)

    def test_compaction_is_counted_and_history_is_kept(self):
        path = self.write([META, msg("user", "before"),
                           line("compacted", {"replacement_history": []}),
                           msg("assistant", "after")])
        converter = self.convert(path)
        self.assertEqual(1, converter.skipped["compacted"])
        self.assertEqual(2, converter.turns)

    def test_bad_input(self):
        missing = os.path.join(self.dir, "absent.jsonl")
        status, out, err = self.cli(missing)
        self.assertEqual(2, status)
        self.assertIn("cannot read", err)
        self.assertIn(TOOL.USAGE, err)
        status, out, err = self.cli(missing, missing)
        self.assertEqual(2, status)
        self.assertIn("one rollout file", err)
        status, out, err = self.cli("--wat", missing)
        self.assertEqual(2, status)
        self.assertIn("unknown flag", err)


if __name__ == "__main__":
    unittest.main(verbosity=2)
