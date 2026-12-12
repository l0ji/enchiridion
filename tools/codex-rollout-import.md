# Codex rollout import preview

Convert one Codex CLI rollout JSONL into Enchiridion import JSONL without
opening a database or a socket. Dry run first:

```sh
python3 tools/codex-rollout-import.py ROLLOUT.jsonl
```

Only `response_item` records with a `message` from `user` or `assistant` are
read. Tool calls, tool output, reasoning, `event_msg` duplicates, developer or
system messages, and injected `<environment_context>` or `<user_instructions>`
blocks are counted and skipped. A `compacted` record is counted but its
`replacement_history` is not replayed; earlier turns stay in the export because
Enchiridion imports what was said, not the vendor's provider context.

## Export and quarantine

```sh
python3 tools/codex-rollout-import.py ROLLOUT.jsonl --export > preview.jsonl
python3 tools/conversation-quarantine.py preview.jsonl --output quarantine.db
```

Each record carries `session`, `role`, `body`, optional `ts` in Unix seconds,
and a `source` object with the rollout file, line, vendor session id, item id
when present, and timestamp. The session is `codex:<vendor id>`, or
`codex:<file stem>` when the file has no `session_meta`.

The quarantine archive is separate from the agent, retrieval, and T2, and
grants no authority. See [conversation-quarantine.md](conversation-quarantine.md).

> [!warning]
> `memory import` refuses records whose `source.kind` is `codex-rollout`, and
> the refusal aborts the whole import transaction. That path would otherwise
> give every imported user turn owner provenance (authority 5). Keep exports in
> quarantine until import provenance is fixed.

## Limits

Fixed hard limits: 5000 turns, 64 MiB per file, 1 MiB per line, 20000
characters per message. The dry run reports skips and whether a limit stopped
the read. `--export` writes records to stdout and the counts to stderr.

## Tests

```sh
python3 tools/test-codex-rollout-import.py
```

The tests build synthetic rollout files in a temporary directory and do not
read `~/.codex`, credentials, or the Enchiridion store.
