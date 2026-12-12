#!/usr/bin/env python3
"""Convert a Codex CLI rollout JSONL into Enchiridion import JSONL, offline.

Text user and assistant messages only. Tools, reasoning, and injected context
are skipped and counted. It opens no database or socket and writes no file.
"""

import datetime
import json
import os
import sys
from collections import Counter

PROG = "codex-rollout-import"
USAGE = "Usage: codex-rollout-import [--export] ROLLOUT.jsonl"
WARNING = (
    "warning: memory import refuses codex-rollout exports (their user turns "
    "would get owner provenance). Keep them in quarantine, not the live store."
)
MAX_TURNS = 5000
MAX_BYTES = 64 * 1024 * 1024
MAX_LINE = 1024 * 1024
MAX_MESSAGE = 20000
HELP = """%s

  --export   write import records to stdout
  --help     show this help

Hard limits: %d turns, %d MiB, %d MiB per line, %d characters per message.
The default is a dry run with counts.
""" % (USAGE, MAX_TURNS, MAX_BYTES >> 20, MAX_LINE >> 20, MAX_MESSAGE)
TEXT_PARTS = ("input_text", "output_text")
ROLES = ("user", "assistant")
SYNTHETIC = ("<environment_context", "<user_instructions")


def unix_time(value):
    """Return VALUE as positive Unix seconds, or None."""
    if not isinstance(value, str) or not value.strip():
        return None
    text = value.strip()
    if text.endswith(("Z", "z")):
        text = text[:-1] + "+00:00"
    try:
        moment = datetime.datetime.fromisoformat(text)
    except ValueError:
        return None
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=datetime.timezone.utc)
    seconds = int(moment.timestamp())
    return seconds if seconds > 0 else None


class Converter:
    """Turn one rollout stream into import records under fixed limits."""

    def __init__(self, path):
        self.path = path
        self.stem = os.path.splitext(os.path.basename(path))[0]
        self.session_id = None
        self.lines = 0
        self.turns = 0
        self.limit_reached = False
        self.roles = Counter()
        self.skipped = Counter()

    def records(self, handle):
        """Yield import records from HANDLE and update the counts."""
        number = 0
        while True:
            if handle.tell() > MAX_BYTES:
                self.limit_reached = True
                return
            raw = handle.readline(MAX_LINE + 1)
            if not raw:
                return
            number += 1
            self.lines += 1
            if len(raw) > MAX_LINE:
                while not raw.endswith(b"\n") and handle.tell() <= MAX_BYTES:
                    more = handle.readline(MAX_LINE + 1)
                    if not more:
                        break
                    raw = more
                self.skipped["oversize line"] += 1
                continue
            try:
                text = raw.decode("utf-8")
                if not text.strip():
                    continue
                entry = json.loads(text)
            except (UnicodeDecodeError, json.JSONDecodeError):
                self.skipped["unreadable"] += 1
                continue
            if not isinstance(entry, dict):
                self.skipped["unreadable"] += 1
                continue
            record = self.record(entry, number)
            if record is None:
                continue
            if self.turns >= MAX_TURNS:
                self.limit_reached = True
                return
            self.turns += 1
            self.roles[record["role"]] += 1
            yield record

    def record(self, entry, number):
        """Return one import record for ENTRY, or None when it carries no turn."""
        kind = entry.get("type")
        payload = entry.get("payload")
        if kind == "session_meta":
            if not self.turns and isinstance(payload, dict):
                identifier = payload.get("id") or payload.get("session_id")
                if isinstance(identifier, str) and identifier.strip():
                    self.session_id = identifier.strip()
            return None
        if kind != "response_item" or not isinstance(payload, dict):
            self.skipped[str(kind or "unknown")] += 1
            return None
        item = payload.get("type")
        if item != "message":
            self.skipped[str(item or "unknown")] += 1
            return None
        role = payload.get("role")
        if role not in ROLES:
            self.skipped[str(role or "unknown")] += 1
            return None
        texts = []
        for part in payload.get("content") or []:
            if isinstance(part, dict) and part.get("type") in TEXT_PARTS:
                value = part.get("text")
                if isinstance(value, str) and value.strip():
                    texts.append(value)
        if not texts:
            self.skipped["no text"] += 1
            return None
        text = "\n".join(texts)
        if len(text) > MAX_MESSAGE:
            self.skipped["oversize message"] += 1
            return None
        if text.lstrip().lower().startswith(SYNTHETIC):
            self.skipped["synthetic context"] += 1
            return None
        source = {"kind": "codex-rollout", "file": self.path, "line": number}
        optional = (("session_id", self.session_id),
                    ("item_id", payload.get("id")),
                    ("timestamp", entry.get("timestamp")))
        source.update({name: value.strip() for name, value in optional
                       if isinstance(value, str) and value.strip()})
        record = {"session": "codex:" + (self.session_id or self.stem),
                  "role": role, "body": text, "source": source}
        seconds = unix_time(source.get("timestamp"))
        if seconds:
            record["ts"] = seconds
        return record


def parse_args(argv):
    """Return (EXPORT, PATH), (None, None) for help, or raise ValueError."""
    flags = [argument for argument in argv if argument.startswith("-")]
    files = [argument for argument in argv if not argument.startswith("-")]
    if any(flag in ("-h", "--help") for flag in flags):
        return None, None
    unknown = [flag for flag in flags if flag != "--export"]
    if unknown:
        raise ValueError("unknown flag %s" % unknown[0])
    if len(files) != 1:
        raise ValueError("give exactly one rollout file")
    return "--export" in flags, files[0]


def fail(message):
    """Report MESSAGE and the usage, and return exit status 2."""
    print("%s: %s\n\n%s" % (PROG, message, USAGE), file=sys.stderr)
    return 2


def main(argv=None):
    """Run the converter and return its exit status."""
    try:
        export, path = parse_args(sys.argv[1:] if argv is None else argv)
    except ValueError as error:
        return fail(str(error))
    if export is None:
        print(HELP)
        return 0
    try:
        handle = open(path, "rb")
    except OSError as error:
        return fail("cannot read %s: %s" % (path, error.strerror or error))

    converter = Converter(path)
    try:
        with handle:
            for record in converter.records(handle):
                if export:
                    print(json.dumps(record, ensure_ascii=False,
                                     separators=(",", ":")), flush=True)
    except BrokenPipeError:
        os._exit(1)

    summary = "%s: %d lines, %d turns (user %d, assistant %d)" % (
        PROG, converter.lines, converter.turns,
        converter.roles["user"], converter.roles["assistant"])
    if converter.skipped:
        summary += ", skipped " + ", ".join(
            "%s %d" % pair for pair in sorted(converter.skipped.items()))
    if converter.limit_reached:
        summary += ", limit reached"
    print(summary, file=sys.stderr if export else sys.stdout)
    if not export:
        print("%s: dry run, no records written; add --export to write JSONL" % PROG,
              file=sys.stderr)
    print(WARNING, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
