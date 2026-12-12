# Session fork export

Copy the store first, then read only the copy:

```sh
sqlite3 LIVE.db ".backup /tmp/fork.db"
python3 tools/session-fork.py /tmp/fork.db --session SESSION --up-to EPISODE
```

`--up-to` is inclusive. Dry run is the default and prints what would be
exported; `--export` writes neutral JSONL to stdout, one record per line, and
sends its summary and warning to stderr. `--exclude ID[,ID...]` suppresses
episode ids (repeatable, at most 64).

Find the session and a cut point in the copy:

```sh
sqlite3 -readonly /tmp/fork.db \
  "SELECT session, COUNT(*), MIN(id), MAX(id) FROM episodes GROUP BY session"
```

## What a record holds

`session`, `role`, `body`, `ts`, and a `source` object with `kind`
(`enchiridion-episodes`), `file`, `episode_id`, `channel`, `final_p`,
`stored_provenance`, and `stored_authority`. The `stored_*` fields describe the
row that was read; they are not the authority or provenance of a claim. Records
are in episode id order, so a row's timestamp never reorders the transcript.

## What is kept

| episode row | exported |
| --- | --- |
| user turn | yes |
| assistant reply, `final_p` 1 or NULL | yes |
| assistant tool round, `final_p` 0 | no |
| tool result, role `tool` | no |
| saved memory, role `memory` | no |
| sleep channel | no |
| id listed in `--exclude` | no |

`--up-to` bounds the read; later rows are counted in the report and never
selected. Summaries, assertions, derived claims, and the plan tables are never
selected. A record cap of 5000 rows and a body cap of 20000 characters are
fixed; a capped run says so, and a body over the cap is dropped whole, never
truncated.

## Safety

The copy is opened with a `mode=ro&immutable=1` URI. `mode=ro` alone is not
enough: on a WAL-mode database it creates `-shm` and `-wal` files beside the
input, which is a journal-mode race. `immutable=1` takes no locks and creates no
files, so:

> [!warning]
> The input must not change while the export runs. Immutable reads take no locks
> and ignore any journal: a bare `cp` of a live WAL-mode file can lack rows that
> are still in its `-wal` (in a probe, such a copy had no table at all), and a
> file rewritten mid-run can yield mixed pages. Make the copy with
> `sqlite3 '.backup'` and leave it alone until the export finishes.

A `-wal`, `-shm`, or `-journal` sidecar is refused because the file is then not
a standalone copy. The default live store
(`$ENCHIRIDION_HOME/agents/default/memory.db`) is refused by path, but a
configured `:db` path cannot be detected here, so pass a copy. Exit status is 2
for bad input or an unreadable file and 1 when the session or boundary episode
is missing.

## Quarantine

The export is not loadable as a trusted transcript: `memory import` refuses any
record whose `source.kind` is `codex-rollout` or `enchiridion-episodes` and
aborts that import. Use `tools/conversation-quarantine.py` instead. It checks
the same record contract (session, role, body under 20000 characters, source
kind and id) and can keep the records in a separate archive:

```sh
python3 tools/session-fork.py /tmp/fork.db --session SESSION --up-to EPISODE \
  --export > /tmp/fork.jsonl
python3 tools/conversation-quarantine.py /tmp/fork.jsonl                 # validate
python3 tools/conversation-quarantine.py /tmp/fork.jsonl \
  --output /tmp/quarantine.db                                            # archive
```

The archive is a private SQLite file, not the live store, and it gives the rows
no authority. Any later promotion into memory must assign a lower authority than
owner on purpose, and must not reuse `memory import` to bypass the refusal.

## Tests

```sh
python3 tools/test-session-fork.py
```

The tests build a synthetic store in a temporary directory, including rows the
export must drop, and check that no journal or shared-memory file appears. They
never read a real store or a live path.
