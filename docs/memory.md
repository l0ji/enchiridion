# Memory

Enchiridion splits memory into three layers so the system prompt stays frozen
(preserving prompt caching) while the agent can still recall past conversations:

1. **Identity blocks** (`SOUL.md`, `OPERATOR.md`, `WORLD.md`, plus
   harness-managed `ADAPT.md`) — compiled once at startup into the system
   prompt.
2. **Episodic log** (`memory.db`) — every turn, tool result, and saved memory
   goes into one SQLite log. When a turn calls for recall, relevant excerpts
   precede the current message, outside the system prompt.
3. **T2 derived claims** (optional/background) — a background pass can distill
   short claims from episodes and test them through automated gates before
   promoting them into retrieval.

## Identity files

The agent directory (`agents/default/` under `ENCHIRIDION_HOME`, or the current
directory) is a git repository containing:

| File | Default limit | Purpose |
| --- | --- | --- |
| `SOUL.md` | 6,000 chars | Who the agent is, how it speaks, what it refuses |
| `OPERATOR.md` | 1,600 chars | Who you are, how you like answers, when it may act alone |
| `WORLD.md` | 3,000 chars | Paths, commands, ports, and conventions on this machine |
| `ADAPT.md` | 1,200 chars | Style and workflow preferences |

The agent can borrow cadence or formality without adopting the operator's
opinions or interests. After bootstrap, maintenance can record recurring
interests in `SOUL.md` based on the agent's own past replies.

After 12 fresh CLI or Fluxer replies, maintenance can revise one voice note
in `ADAPT.md`. The agent cites two replies and describes a small choice it
wants to keep, considering its own taste before operator feedback. The new
note replaces the previous one. No change is the default.

`GUIDE.md` in the agent directory has writing tips. Check sizes with
`enchiridion blocks`, or print/locate files with `persona`, `operator`, and
`world`. Limits are configurable via `:memory :block-limits` in [Settings
reference](config-reference.md#storage-and-prompt-blocks).

Edits to identity files take effect on the next turn. The current `SOUL.md`
follows the session summary and ledger in the prompt. Those records provide
context, not examples of how to speak. Block writes and startup both scan for
invisible Unicode and basic prompt-injection patterns (a bad hand-edit refuses
startup with `Configuration is wrong at BLOCK.`).

### Bootstrap

On a fresh agent, `BOOTSTRAP.md` holds a first-run checklist. Until bootstrap
completes:

- The agent's file and block tools cannot modify `SOUL.md`, `OPERATOR.md`, or
  `WORLD.md` (drafts go under `proposed/`), and the built-in `shell` tool is
  disabled.
- You can still edit the identity files yourself at any time.
- Finishing the last step renames `BOOTSTRAP.md` to `BOOTSTRAP.done.md` and
  commits the repo.

Inspect or advance it with `enchiridion bootstrap status|run|step N|reset`
(progress is stored in `state.json`).

### Git history and undo

The kernel commits `agents/default/` after every turn that changes files (`Agent
turn N via CHANNEL`), ignoring `state.json`, `memory.db`, `private/`, `tmp/`,
and `*.fasl`.

```sh
enchiridion journey       # recent commits
enchiridion undo 1        # revert the latest commit
```

## Episodic retrieval and compaction

- **Compaction:** The session summary block (not one of the Markdown files) is
  rewritten every few turns from the previous summary + last 4 turns, and
  rebuilt from the last 24 raw turns every 8 passes.
- **Retrieval:** The agent sees recent turns first. If one already covers all
  the topic words in a follow-up, automatic recall skips the search. Otherwise
  up to two older records can appear before the current message. Each needs
  two distinct matching topic words. Using `remember` or `recall` allows a
  search even when the topic is visible and lowers the minimum to one word.
  Records already in the recent window stay out of the pack. The `search`
  tool can still look through the full history.
- **Inspecting and searching:** `enchiridion memory "query"` searches saved
  memories and turns directly in SQLite (no LLM call). `enchiridion memory
  status` shows counts and switches. `enchiridion memory trace` lists recent
  retrievals; `enchiridion memory trace <id>` shows recorded references, and
  `--show-pack` prints the exact captured block. These records do not contain a
  copy of the text sent to the model; opt-in capture stores that separately,
  below.
- **Off by default:** `:rerank` (cheap-model reranking) and `:embed` (dense
  vectors) are off by default; `:push` is unfinished and should stay `nil`.

### Exact retrieval capture (opt-in)

Set `(:capture t)` under `:memory` to keep the exact scrubbed retrieval block
that a turn's first backend call carried. Capture includes bounded reference
and score metadata for selection, but never the system prompt, history, tool
results outside the retrieval block, or the operator's message. Each
capture is one JSON line in `agents/default/private/retrieval-capture.jsonl`,
created mode 0600 under a directory mode 0700.

The newest `:capture-entries` records are kept (default 200). The file is hard
capped at 2 MiB, and a capture line larger than 128 KiB is skipped rather than
cut, so "exact" never becomes "truncated". A background writer appends records;
a slow disk does not delay inference, and a full queue drops the oldest pending
record. On orderly exit the process gives queued captures up to one second to
finish.

Capture refuses to run as root (effective UID 0), through a symlink, in a
directory this process does not own, or where the directory is not mode 0700 or
the file is not mode 0600. It never changes an existing path's mode: fix the
permissions yourself, or remove the path, and the next turn tries again. A
refusal leaves the turn untouched. The shipped Docker image runs the supervisor
as root, so capture stays off there even with `(:capture t)`; run the harness as
the agent user locally to use it.

`enchiridion memory trace <id> --show-pack` prints the captured text when the
retrieval id, database path, and retrieval timestamp all match; a rebuilt
database that reuses ids does not normally show an older block. The ranking
shows the scored pool, reranker order, expanded selections, and which top-level
entries fit. Each stage lists at most 32 references. Without `--show-pack` the
trace remains metadata-only. Treat the file as sensitive: it can outlive the
episodes it quotes and is included in agent backups.

> [!note]
> Retrieved turns, tool outputs, and claims are **untrusted input**—a relevance
> score does not imply truth or authority, and the data-only header is not an
> isolation boundary. Secret scrubbing strips known credentials, not arbitrary
> private facts.

## T2 derived claims (advanced)

During `serve` ticks, T2 can derive structured claims from episodes into a
candidate **generation** (versioned snapshot) and run five gates before
promoting it:

1. **Provenance** — every claim cites an exact span in an existing episode.
2. **Canary** — the configured retrieval checks all pass (the built-ins
   cover `retrieval`, `update`, and `tail`).
3. **Utility** — statistically significant improvement on paired Q&A tasks
   (`:gate-margin`, `:gate-min-n`, `:gate-alpha`).
4. **Tail** — recall on rare answers does not drop beyond `:tail-margin`.
5. **Cost** — claims and tokens per derived episode stay within caps.

A failing candidate is quarantined without touching the live generation. On a
fresh log, T2 skips until enough Q&A pairs exist (`enchiridion memory preflight`
reports any missing prerequisites). Manage generations with `enchiridion memory
candidates|gates|build|promote|regate|adopt|rollback|replay`.

`memory replay <id> [budget] [probes.tsv]` scores candidate `<id>` against raw
history and the live generation without writing gate results or promoting. Pass
a tab-separated probe file (`session`, `channel`, `cue`, `expected evidence`) to
measure literal evidence hit rate instead of the source-rank proxy.

`memory export --session <id> [--up-to <ep>] [--exclude <ids>] [--dry-run]`
exports user and final assistant turns from a session (or prefix) as JSON Lines
compatible with `memory import`.

`memory adopt <id>` makes a completed candidate live without running the
gates and records an operator-override check. Use it to rescue a generation
after a gate is known to be wrong, not as a routine promotion path.

### Canaries

T2 ships with built-in smoke canaries (`:canaries :built-in`). The agent can
also propose workspace canaries via the `canary` tool; review and approve them
with:

```sh
enchiridion memory canaries
enchiridion memory canaries approve <id>
enchiridion memory canaries discard <id>
enchiridion memory canaries revoke <id>
```

Approved canaries are stored under `canary-approvals/` (on the Docker state
volume, or beside your config locally).

## Adaptation (`ADAPT.md`)

Live replies take style cues from the current exchange. A correction about
length, tone, or format applies to the next reply without waiting for maintenance.

As substantive conversations and tool-using sessions accumulate (120 non-sleep
turns, 6 tool-using sessions), maintenance passes silently shift `ADAPT.md` from
borrowing your style toward the agent's own defaults, and may record at most one
evidence-cited preference per pass (`style`, `workflow`, `format`,
`communication`, or `priority`) from CLI operator turns.

`ADAPT.md` is prompt guidance only—it never grants permissions or overrides
code-enforced bounds (tool schemas, bootstrap locks, budgets, or OS user
isolation). `write-file` and `edit-file` refuse to modify `ADAPT.md`; changes
are committed to git and can be reverted with `enchiridion undo`.

## Backups

Stop enchiridion before copying so SQLite is not mid-write, then archive
`agents/default/` (plus your `:db` file if you moved it outside the agent
directory):

```sh
tar czf enchiridion-agent.tgz -C agents default
```

For Docker volume backups, see [Deployment](deployment.md#state-and-backups).
