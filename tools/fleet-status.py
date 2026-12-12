#!/usr/bin/env python3
"""Read status from independently supervised Enchiridion instances."""

import argparse
import json
from pathlib import Path
import time


STATUS_LIMIT = 65536
FRESH_SECONDS = 10
UNIX_EPOCH = 2208988800


def inspect(run, now):
    try:
        with (run / "enchiridion.status").open("rb") as stream:
            raw = stream.read(STATUS_LIMIT + 1)
        if len(raw) > STATUS_LIMIT:
            return "unreadable", None
        status = json.loads(raw)
    except (OSError, ValueError, RecursionError):
        return "unreadable", None
    if (not isinstance(status, dict) or type(status.get("updated")) is not int
            or type(status.get("running")) is not bool):
        return "unreadable", None
    if not status["running"]:
        return "stopped", status
    age = now - status["updated"]
    return ("running" if 0 <= age <= FRESH_SECONDS else "stale"), status


def main():
    parser = argparse.ArgumentParser(
        prog="fleet-status.py", description=__doc__)
    parser.add_argument("run", nargs="+", type=Path, help="supervisor run directories")
    args = parser.parse_args()
    now = int(time.time()) + UNIX_EPOCH
    failed = False
    for run in args.run:
        state, status = inspect(run, now)
        failed |= state != "running"
        print(state, json.dumps(str(run)), end="")
        for field in ("pid", "generation"):
            if status is not None and type(status.get(field)) is int:
                print(f" {field}={status[field]}", end="")
        print()
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
