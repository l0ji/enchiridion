#!/usr/bin/env python3
"""Tests for tools/folding-eval.py. All fixtures are synthetic."""

import contextlib
import importlib.util
import io
import json
import pathlib
import tempfile
import unittest

MODULE_PATH = pathlib.Path(__file__).with_name("folding-eval.py")
SPEC = importlib.util.spec_from_file_location("folding_eval", MODULE_PATH)
TOOL = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(TOOL)

DEMO = pathlib.Path(__file__).with_name("folding-demo")


def parts():
    """Return a small transcript, span plan, and rolling checkpoints."""
    records = [
        {"id": "r1", "role": "user", "text": "Rotate the key alpha-1."},
        {"id": "r2", "role": "assistant", "text": "Rotated to alpha-1."},
        {"id": "r3", "role": "user", "text": "Node beta-2 is ready."},
        {"id": "r4", "role": "assistant", "text": "Node beta-2 confirmed."},
        {"id": "r5", "role": "user", "text": "Keep gamma-3 verbatim."},
    ]
    spans = [
        {"id": "s1", "sources": ["r1", "r2"],
         "summary": "Rotated key alpha-1."},
        {"id": "s2", "sources": ["r3", "r4"],
         "summary": "Node beta-2 ready."},
    ]
    checkpoints = [
        {"through": "r2", "text": "Rotated key alpha-1."},
        {"through": "r4", "text": "Rotated key alpha-1; node ready."},
    ]
    return records, spans, checkpoints


def copies():
    """Return independent copies of the standard fixture."""
    records, spans, checkpoints = parts()
    return ([dict(record) for record in records],
            [dict(span, sources=list(span["sources"])) for span in spans],
            [dict(checkpoint) for checkpoint in checkpoints])


class EvaluateTest(unittest.TestCase):
    """Check metrics, tail assembly, budget, and plan validation."""

    def assert_error(self, fragment, records, spans, checkpoints, **kwargs):
        with self.assertRaises(TOOL.FoldingError) as caught:
            TOOL.evaluate(records, spans, checkpoints, **kwargs)
        self.assertIn(fragment, str(caught.exception))

    def test_metrics_and_verbatim_tail(self):
        report = TOOL.evaluate(*parts(), tail=1)
        self.assertEqual(2, report["evidence"]["total"])
        self.assertEqual(2, report["folded"]["summary_hits"])
        self.assertEqual(1, report["rolling"]["summary_hits"])
        self.assertEqual(2, report["folded"]["prompt_hits"])
        self.assertEqual(1, report["rolling"]["prompt_hits"])
        self.assertEqual(1, report["comparison"]["summary_hit_delta"])
        self.assertEqual(["r5"], report["transcript"]["tail_ids"])
        self.assertEqual("offline lexical evidence survival, not answer quality",
                         report["scope"])

        tail = "user: Keep gamma-3 verbatim.\n"
        folded = ("[span s1] Rotated key alpha-1.\n"
                  "[span s2] Node beta-2 ready.\n")
        rolling = "[rolling] Rotated key alpha-1; node ready.\n"
        self.assertEqual(len(tail), report["transcript"]["tail_chars"])
        self.assertEqual(len(folded) + len(tail),
                         report["folded"]["prompt_chars"])
        self.assertEqual(len(rolling) + len(tail),
                         report["rolling"]["prompt_chars"])

    def test_equal_budget_boundary(self):
        report = TOOL.evaluate(*parts(), tail=1)
        size = max(report["folded"]["prompt_chars"],
                   report["rolling"]["prompt_chars"])
        exact = TOOL.evaluate(*parts(), tail=1, budget=size)
        self.assertEqual(size, max(exact["folded"]["prompt_chars"],
                                   exact["rolling"]["prompt_chars"]))
        self.assert_error("over the", *parts(), tail=1, budget=size - 1)

    def test_derived_evidence_is_unique_and_from_the_prefix(self):
        records, spans, checkpoints = parts()
        self.assertEqual(["alpha-1", "beta-2"],
                         TOOL.derive_evidence(records[:-1]))
        self.assertEqual(2, len(TOOL.derive_evidence(records[:-1])))

    def test_derived_evidence_is_capped(self):
        records = [{"id": "r%d" % index, "role": "user",
                    "text": "tag-%03d" % index}
                   for index in range(1, 251)]
        self.assertEqual(TOOL.MAX_EVIDENCE,
                         len(TOOL.derive_evidence(records)))

    def test_record_and_span_validation(self):
        records, spans, checkpoints = parts()
        duplicate = records + [dict(records[0])]
        self.assert_error("duplicate transcript record id", duplicate,
                          spans, checkpoints, tail=1)
        cases = [
            ([dict(spans[0], sources=["r1", "r9"]), spans[1]],
             "unknown source"),
            ([spans[0], dict(spans[1], sources=["r4"])],
             "does not start at the next uncovered record"),
            ([spans[0], dict(spans[1], sources=["r2", "r3", "r4"])],
             "does not start at the next uncovered record"),
            ([dict(spans[0], sources=["r1", "r3"]), spans[1]],
             "not contiguous"),
            ([dict(spans[0], sources=["r1", "r1"]), spans[1]],
             "not unique and ordered"),
            ([dict(spans[0], sources=["r2", "r1"]), spans[1]],
             "not unique and ordered"),
            ([dict(spans[0], sources=["r1", "r2", "r3", "r4", "r5"])],
             "reaches into the verbatim tail"),
            ([spans[0]], "spans cover 2 of 4 prefix records"),
            ([], "spans must cover the 4 prefix records"),
            ([dict(spans[0], id="s1"), dict(spans[1], id="s1")],
             "duplicate span id"),
            ([dict(spans[0], sources=[]), spans[1]], "names no sources"),
        ]
        for bad_spans, fragment in cases:
            with self.subTest(fragment=fragment):
                self.assert_error(fragment, records, bad_spans, checkpoints,
                                  tail=1)

    def test_checkpoint_validation(self):
        records, spans, checkpoints = parts()
        cases = [
            ([dict(checkpoints[0], through="r9"), checkpoints[1]],
             "unknown record"),
            ([dict(checkpoints[0], through="r4"),
              dict(checkpoints[1], through="r2")],
             "out of order or in the tail"),
            ([checkpoints[0], dict(checkpoints[1], through="r5")],
             "out of order or in the tail"),
            ([{"through": "r3", "text": "recap"}],
             "last checkpoint ends at 'r3', not 'r4'"),
            ([], "rolling needs at least one checkpoint"),
        ]
        for bad_checkpoints, fragment in cases:
            with self.subTest(fragment=fragment):
                self.assert_error(fragment, records, spans, bad_checkpoints,
                                  tail=1)

    def test_bounds(self):
        records, spans, checkpoints = parts()
        self.assert_error("at least one verbatim record", records, spans,
                          checkpoints, tail=0)
        self.assert_error("leaves no prefix", records, spans, checkpoints,
                          tail=5)
        self.assert_error("positive character count", records, spans,
                          checkpoints, tail=1, budget=0)
        self.assert_error("transcript is empty", [], spans, checkpoints, tail=1)


class LoaderTest(unittest.TestCase):
    """Check bounded parsing and provenance checks."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def write(self, name, text):
        path = self.root / name
        path.write_text(text, encoding="utf-8")
        return path

    def write_records(self, records):
        return self.write("transcript.jsonl", "".join(
            json.dumps(record) + "\n" for record in records))

    def test_transcript_parses_blank_crlf_and_default_role(self):
        path = self.write("t.jsonl", "\n" + json.dumps(
            {"id": "r1", "text": "hello"}) + "\r\n")
        records = TOOL.load_transcript(path)
        self.assertEqual(("r1", "unknown", "hello"),
                         (records[0]["id"], records[0]["role"],
                          records[0]["text"]))

    def test_transcript_reports_bad_shapes(self):
        cases = [
            ('{"id": "r1", "text": "ok"}\nnot json\n', ":2: unreadable"),
            ('[1]\n', "record must be an object"),
            ('{"id": "r1"}\n', "no string text"),
            ('{"id": "r1", "text": "x", "role": "bad role"}\n', "role"),
            ("", "no transcript records"),
        ]
        for text, fragment in cases:
            with self.subTest(fragment=fragment):
                path = self.write("bad.jsonl", text)
                with self.assertRaises(TOOL.FoldingError) as caught:
                    TOOL.load_transcript(path)
                self.assertIn(fragment, str(caught.exception))

    def test_transcript_has_an_aggregate_byte_cap(self):
        old_limit = TOOL.MAX_TRANSCRIPT_BYTES
        TOOL.MAX_TRANSCRIPT_BYTES = 64
        try:
            path = self.write("bounded.jsonl", "".join(
                json.dumps({"id": "r%d" % index, "text": "x" * 20}) + "\n"
                for index in range(3)))
            with self.assertRaises(TOOL.FoldingError) as caught:
                TOOL.load_transcript(path)
            self.assertIn("transcript exceeds 64 bytes", str(caught.exception))
        finally:
            TOOL.MAX_TRANSCRIPT_BYTES = old_limit

    def test_transcript_rejects_duplicates_and_bounds(self):
        records = [{"id": "r1", "text": "a"}, {"id": "r1", "text": "b"}]
        with self.assertRaises(TOOL.FoldingError) as caught:
            TOOL.load_transcript(self.write_records(records))
        self.assertIn("duplicate record id", str(caught.exception))

        old_line, old_records = TOOL.MAX_LINE_BYTES, TOOL.MAX_RECORDS
        try:
            TOOL.MAX_LINE_BYTES = 10
            with self.assertRaises(TOOL.FoldingError):
                TOOL.load_transcript(self.write("long.jsonl", "x" * 20 + "\n"))
            TOOL.MAX_LINE_BYTES, TOOL.MAX_RECORDS = old_line, 1
            with self.assertRaises(TOOL.FoldingError) as caught:
                TOOL.load_transcript(self.write_records(records[:1] + [
                    {"id": "r2", "text": "b"}]))
            self.assertIn("more than 1 records", str(caught.exception))
        finally:
            TOOL.MAX_LINE_BYTES, TOOL.MAX_RECORDS = old_line, old_records

    def test_spans_and_checkpoints_accept_lists_and_objects(self):
        spans = [{"id": "s1", "sources": ["r1"], "summary": "recap"}]
        for payload in (spans, {"spans": spans}):
            with self.subTest(payload=payload):
                path = self.write("spans.json", json.dumps(payload))
                self.assertEqual("s1", TOOL.load_spans(path)[0]["id"])
        checkpoints = [{"through": "r1", "text": "recap"}]
        for payload in (checkpoints, {"checkpoints": checkpoints}):
            with self.subTest(payload=payload):
                path = self.write("rolling.json", json.dumps(payload))
                self.assertEqual("r1",
                                 TOOL.load_checkpoints(path)[0]["through"])

    def test_spans_and_checkpoints_reject_bad_shapes(self):
        span_cases = [
            ({"spans": []}, "non-empty spans list"),
            ([{"sources": ["r1"], "summary": "x"}], "span 1 id"),
            ([{"id": "s1", "sources": [], "summary": "x"}],
             "names no sources"),
            ([{"id": "s1", "sources": ["r1"], "summary": " "}],
             "has no summary"),
            ([[]], "must be an object"),
        ]
        for payload, fragment in span_cases:
            with self.subTest(fragment=fragment):
                path = self.write("bad-spans.json", json.dumps(payload))
                with self.assertRaises(TOOL.FoldingError) as caught:
                    TOOL.load_spans(path)
                self.assertIn(fragment, str(caught.exception))
        checkpoint_cases = [
            ({"checkpoints": []}, "non-empty checkpoints list"),
            ([{"text": "x"}], "checkpoint 1 through"),
            ([{"through": "r1", "text": ""}], "has no text"),
            ([[]], "must be an object"),
        ]
        for payload, fragment in checkpoint_cases:
            with self.subTest(fragment=fragment):
                path = self.write("bad-rolling.json", json.dumps(payload))
                with self.assertRaises(TOOL.FoldingError) as caught:
                    TOOL.load_checkpoints(path)
                self.assertIn(fragment, str(caught.exception))


class CliTest(unittest.TestCase):
    """Exercise main(), the demo fixture, and failures."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        records, spans, checkpoints = parts()
        self.transcript = self.write("t.jsonl", "".join(
            json.dumps(record) + "\n" for record in records))
        self.spans = self.write("s.json", json.dumps({"spans": spans}))
        self.rolling = self.write("r.json", json.dumps(
            {"checkpoints": checkpoints}))

    def tearDown(self):
        self.temp.cleanup()

    def write(self, name, text):
        path = self.root / name
        path.write_text(text, encoding="utf-8")
        return path

    def run_cli(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = TOOL.main(args)
        return status, out.getvalue(), err.getvalue()

    def test_json_report(self):
        status, out, err = self.run_cli(
            "--tail", "1", str(self.transcript), str(self.spans),
            str(self.rolling))
        self.assertEqual(0, status, err)
        report = json.loads(out)
        self.assertEqual(1, report["comparison"]["summary_hit_delta"])
        self.assertEqual(["r5"], report["transcript"]["tail_ids"])

    def test_help_and_bad_usage(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            with self.assertRaises(SystemExit) as caught:
                TOOL.main(["--help"])
        self.assertEqual(0, caught.exception.code)
        self.assertIn("usage:", out.getvalue().lower())
        with contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(err):
            with self.assertRaises(SystemExit) as caught:
                TOOL.main(["--tail", "0", "a", "b", "c"])
        self.assertEqual(2, caught.exception.code)
        self.assertIn("--tail must be at least 1", err.getvalue())

    def test_missing_file_and_over_budget(self):
        status, out, err = self.run_cli(
            "--tail", "1", str(self.root / "missing"), str(self.spans),
            str(self.rolling))
        self.assertEqual(2, status)
        self.assertIn("cannot read", err)
        status, out, err = self.run_cli(
            "--tail", "1", "--budget", "10", str(self.transcript),
            str(self.spans), str(self.rolling))
        self.assertEqual(2, status)
        self.assertIn("over the 10 character budget", err)

    def test_demo_fixture(self):
        status, out, err = self.run_cli(
            "--tail", "3", str(DEMO / "transcript.jsonl"),
            str(DEMO / "spans.json"), str(DEMO / "rolling.json"))
        self.assertEqual(0, status, err)
        report = json.loads(out)
        self.assertEqual(7, report["evidence"]["total"])
        self.assertEqual(3, report["folded"]["summary_hits"])
        self.assertEqual(1, report["rolling"]["summary_hits"])
        self.assertEqual(5, report["folded"]["prompt_hits"])
        self.assertEqual(4, report["rolling"]["prompt_hits"])
        self.assertEqual(["r8", "r9", "r10"],
                         report["transcript"]["tail_ids"])
        self.assertEqual(2, report["comparison"]["summary_hit_delta"])


if __name__ == "__main__":
    unittest.main()
