import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest


TOOL = Path(__file__).with_name("conversation-quarantine.py")


class QuarantineTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "preview.jsonl"
        self.output = self.root / "quarantine.db"
        codex = {"kind": "codex-rollout", "file": "source.jsonl", "line": 7}
        fork = {"kind": "enchiridion-episodes", "file": "backup.db", "episode_id": 7,
                "authority": 5}
        self.rows = [dict(session="s", role="user", body="fixture", source=codex),
                     dict(session="s", role="assistant", body="reply", source=fork)]
        self.write(self.rows)

    def write(self, rows):
        self.source.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")

    def invoke(self, *args):
        return subprocess.run([sys.executable, str(TOOL), str(self.source), *args],
                              capture_output=True, text=True, check=False)

    def test_preview_and_private_archive(self):
        self.write(self.rows + self.rows[:1])
        preview = self.invoke()
        self.assertEqual(preview.returncode, 0, preview.stderr)
        self.assertIn("Validated 2 records (1 duplicate", preview.stdout)
        self.assertFalse(self.output.exists())
        created = self.invoke("--output", str(self.output))
        self.assertEqual(created.returncode, 0, created.stderr)
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o600)
        with sqlite3.connect(self.output) as conn:
            tables = conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall()
            self.assertEqual(tables, [("quarantined_turns",)])
            self.assertEqual(conn.execute("SELECT role FROM quarantined_turns ORDER BY id").fetchall(),
                             [("user",), ("assistant",)])
        self.assertEqual(self.invoke("--output", str(self.output)).returncode, 1)

    def test_distinct_rows_with_reused_source_identity_are_kept(self):
        rows = [dict(session="s", role="user", body=body,
                     source={"kind": "enchiridion-episodes", "file": "backup.db",
                             "episode_id": 1})
                for body in ("first backup body", "second backup body")]
        self.write(rows)
        created = self.invoke("--output", str(self.output))
        self.assertEqual(created.returncode, 0, created.stderr)
        self.assertIn("Archived 2 records (0 duplicate", created.stdout)
        with sqlite3.connect(self.output) as conn:
            bodies = conn.execute(
                "SELECT body FROM quarantined_turns ORDER BY id").fetchall()
        self.assertEqual([("first backup body",), ("second backup body",)], bodies)

    def test_invalid_record_leaves_no_archive(self):
        self.write(self.rows + [dict(self.rows[0], role="tool")])
        self.assertEqual(self.invoke("--output", str(self.output)).returncode, 1)
        self.assertFalse(self.output.exists())
        self.assertEqual(list(self.root.iterdir()), [self.source])


if __name__ == "__main__":
    unittest.main()
