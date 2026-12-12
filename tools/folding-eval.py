#!/usr/bin/env python3
"""Evaluate a supplied autobiographical folding plan offline.

Spans must tile the prefix without overlap, both prompts keep one verbatim
tail under one character budget, and the report counts lexical evidence
survival, not answer quality. No model or socket is used.
"""

import argparse
import json
import re
import sys

PROG = "folding-eval"
DEFAULT_TAIL = 4
DEFAULT_BUDGET = 4000
MAX_JSON_BYTES = 8 * 1024 * 1024
MAX_LINE_BYTES = 1024 * 1024
MAX_TRANSCRIPT_BYTES = 64 * 1024 * 1024
MAX_RECORDS = 100000
MAX_EVIDENCE = 200
MAX_EVIDENCE_CHARS = 1000
TOKEN = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/-]{2,}[A-Za-z0-9]")

class FoldingError(Exception):
    pass

def need(condition, message):
    if not condition:
        raise FoldingError(message)

def label(value, what):
    need(isinstance(value, str) and value and len(value) <= 128
         and not any(character.isspace() for character in value),
         "%s must be a non-empty label without whitespace" % what)
    return value

def read_list(path, key):
    try:
        with open(path, "rb") as handle:
            raw = handle.read(MAX_JSON_BYTES + 1)
    except OSError as error:
        raise FoldingError("cannot read %s: %s" % (path, error.strerror or error))
    need(len(raw) <= MAX_JSON_BYTES, "%s is larger than %d bytes" % (path, MAX_JSON_BYTES))
    try:
        data = json.loads(raw)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise FoldingError("%s is not valid JSON: %s" % (path, error))
    data = data.get(key) if isinstance(data, dict) else data
    need(isinstance(data, list) and data,
         "%s must hold a non-empty %s list" % (path, key))
    return data

def load_transcript(path):
    records, seen = [], set()
    total_bytes = 0
    try:
        with open(path, "rb") as handle:
            for number, raw in enumerate(iter(lambda: handle.readline(MAX_LINE_BYTES + 1), b""), 1):
                where = "%s:%d" % (path, number)
                need(len(raw) <= MAX_LINE_BYTES,
                     "%s: line is larger than %d bytes" % (where, MAX_LINE_BYTES))
                total_bytes += len(raw)
                need(total_bytes <= MAX_TRANSCRIPT_BYTES,
                     "%s: transcript exceeds %d bytes" % (path, MAX_TRANSCRIPT_BYTES))
                if not raw.strip():
                    continue
                try:
                    item = json.loads(raw)
                except (UnicodeDecodeError, json.JSONDecodeError) as error:
                    raise FoldingError("%s: unreadable line: %s" % (where, error))
                need(isinstance(item, dict), "%s: record must be an object" % where)
                need(isinstance(item.get("text"), str),
                     "%s: record has no string text" % where)
                record_id = label(item.get("id"), "%s: record id" % where)
                need(record_id not in seen,
                     "%s: duplicate record id %r" % (where, record_id))
                seen.add(record_id)
                need(len(records) < MAX_RECORDS,
                     "%s: more than %d records" % (path, MAX_RECORDS))
                records.append({"id": record_id,
                                "role": label(item.get("role", "unknown"),
                                              "%s: role" % where),
                                "text": item["text"]})
    except OSError as error:
        raise FoldingError("cannot read %s: %s" % (path, error.strerror or error))
    need(records, "%s has no transcript records" % path)
    return records

def load_spans(path):
    spans = []
    for index, item in enumerate(read_list(path, "spans"), 1):
        need(isinstance(item, dict), "span %d must be an object" % index)
        span_id = label(item.get("id"), "span %d id" % index)
        sources, summary = item.get("sources"), item.get("summary")
        need(isinstance(sources, list) and sources, "span %r names no sources" % span_id)
        need(isinstance(summary, str) and summary.strip(),
             "span %r has no summary" % span_id)
        spans.append({"id": span_id, "sources": tuple(
            label(source, "span %r source" % span_id) for source in sources),
            "summary": summary})
    return spans

def load_checkpoints(path):
    checkpoints = []
    for index, item in enumerate(read_list(path, "checkpoints"), 1):
        need(isinstance(item, dict),
             "checkpoint %d must be an object" % index)
        through = label(item.get("through"), "checkpoint %d through" % index)
        text = item.get("text")
        need(isinstance(text, str) and text.strip(),
             "checkpoint %r has no text" % through)
        checkpoints.append({"through": through, "text": text})
    return checkpoints

def derive_evidence(prefix):
    evidence, seen = [], set()
    for record in prefix:
        for token in TOKEN.findall(record["text"]):
            if not 4 <= len(token) <= MAX_EVIDENCE_CHARS or token in seen:
                continue
            if not (any(character.isdigit() for character in token)
                    or any(character in "-_/" for character in token)):
                continue
            seen.add(token)
            evidence.append(token)
            if len(evidence) == MAX_EVIDENCE:
                return evidence
    return evidence

def evaluate(transcript, spans, checkpoints, tail=DEFAULT_TAIL,
             budget=DEFAULT_BUDGET):
    """Validate the parts and return a deterministic evidence report."""
    transcript, spans, checkpoints = (tuple(transcript), tuple(spans),
                                      tuple(checkpoints))
    need(transcript, "transcript is empty")
    need(not isinstance(tail, bool) and isinstance(tail, int) and tail > 0,
         "tail must keep at least one verbatim record")
    need(not isinstance(budget, bool) and isinstance(budget, int)
         and budget > 0, "budget must be a positive character count")
    need(tail < len(transcript), "a tail of %d leaves no prefix" % tail)
    positions = {}
    for index, record in enumerate(transcript):
        need(record["id"] not in positions,
             "duplicate transcript record id %r" % record["id"])
        positions[record["id"]] = index
    prefix, tail_records = transcript[:-tail], transcript[-tail:]

    need(spans, "spans must cover the %d prefix records" % len(prefix))
    covered, span_ids = 0, set()
    for span in spans:
        span_id = span["id"]
        need(span_id not in span_ids, "duplicate span id %r" % span_id)
        span_ids.add(span_id)
        need(span["sources"], "span %r names no sources" % span_id)
        places = []
        for source in span["sources"]:
            need(source in positions,
                 "span %r names unknown source %r" % (span_id, source))
            places.append(positions[source])
        need(len(set(places)) == len(places) and places == sorted(places),
             "span %r sources are not unique and ordered" % span_id)
        need(places == list(range(places[0], places[0] + len(places))),
             "span %r sources are not contiguous" % span_id)
        need(places[0] == covered,
             "span %r does not start at the next uncovered record" % span_id)
        need(places[-1] < len(prefix),
             "span %r reaches into the verbatim tail" % span_id)
        covered = places[-1] + 1
    need(covered == len(prefix),
         "spans cover %d of %d prefix records" % (covered, len(prefix)))

    need(checkpoints, "rolling needs at least one checkpoint")
    last = -1
    for checkpoint in checkpoints:
        through = checkpoint["through"]
        need(through in positions, "checkpoint names unknown record %r" % through)
        place = positions[through]
        need(last < place < len(prefix),
             "checkpoint %r is out of order or in the tail" % through)
        last = place
    need(checkpoints[-1]["through"] == prefix[-1]["id"],
         "last checkpoint ends at %r, not %r" %
         (checkpoints[-1]["through"], prefix[-1]["id"]))

    tail_text = "".join("%s: %s\n" % (record["role"], record["text"])
                        for record in tail_records)
    folded = "".join("[span %s] %s\n" % (span["id"], span["summary"])
                     for span in spans) + tail_text
    rolling = "[rolling] %s\n" % checkpoints[-1]["text"] + tail_text
    need(folded.endswith(tail_text) and rolling.endswith(tail_text),
         "internal error: the verbatim tail differs")
    for name, prompt in (("folded", folded), ("rolling", rolling)):
        need(len(prompt) <= budget,
             "%s prompt is %d characters, over the %d character budget" %
             (name, len(prompt), budget))

    evidence = derive_evidence(prefix)
    total = len(evidence)
    folded_summary = "\n".join(span["summary"] for span in spans)
    rolling_summary = checkpoints[-1]["text"]

    def variant(summary, prompt, shape):
        result = dict(shape)
        result.update({
            "prompt_chars": len(prompt),
            "summary_hits": sum(1 for item in evidence if item in summary),
            "prompt_hits": sum(1 for item in evidence if item in prompt)})
        return result

    folded_report = variant(folded_summary, folded, {"spans": len(spans)})
    rolling_report = variant(rolling_summary, rolling,
                             {"through": checkpoints[-1]["through"]})
    comparison = {
        "summary_hit_delta": (folded_report["summary_hits"]
                              - rolling_report["summary_hits"]),
        "prompt_hit_delta": (folded_report["prompt_hits"]
                             - rolling_report["prompt_hits"]),
    }
    return {
        "scope": "offline lexical evidence survival, not answer quality",
        "budget_chars": budget,
        "transcript": {"prefix_records": len(prefix),
                       "tail_chars": len(tail_text),
                       "tail_ids": [record["id"] for record in tail_records]},
        "evidence": {"total": total},
        "folded": folded_report,
        "rolling": rolling_report,
        "comparison": comparison,
    }

def main(argv=None):
    parser = argparse.ArgumentParser(prog=PROG, description=__doc__.splitlines()[0])
    parser.add_argument("transcript")
    parser.add_argument("spans")
    parser.add_argument("rolling")
    parser.add_argument("--tail", type=int, default=DEFAULT_TAIL)
    parser.add_argument("--budget", type=int, default=DEFAULT_BUDGET)
    args = parser.parse_args(sys.argv[1:] if argv is None else argv)
    for value, name in ((args.tail, "tail"), (args.budget, "budget")):
        if value < 1:
            parser.error("--%s must be at least 1" % name)
    try:
        report = evaluate(
            load_transcript(args.transcript), load_spans(args.spans),
            load_checkpoints(args.rolling), tail=args.tail,
            budget=args.budget)
    except (FoldingError, OSError) as error:
        print("%s: %s\n\n%s" % (PROG, error, parser.format_usage().strip()),
              file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2, sort_keys=True, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
