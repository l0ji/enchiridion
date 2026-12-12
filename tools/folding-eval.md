# Offline folding evaluator

`folding-eval.py` compares two supplied folds of an old transcript prefix: one
summary per span, or one cumulative rolling summary. It keeps the same verbatim
tail, checks that spans tile the prefix without overlap, assembles both prompts
under one character budget, and counts which derived evidence markers survive.
It calls no model, opens no socket, and makes no answer-quality claim.

Use synthetic text or an operator-supplied offline corpus that holds no private
state.

## Run

```sh
python3 tools/folding-eval.py --tail 3 \
  tools/folding-demo/transcript.jsonl \
  tools/folding-demo/spans.json \
  tools/folding-demo/rolling.json
```

The report is JSON on stdout. There are three inputs and two options:
`--tail N` keeps N verbatim records (default 4), and `--budget N` is the
character cap for each prompt (default 4000).

## Inputs

### Transcript

JSONL, one message per line. Blank lines are skipped and unknown fields are
ignored.

```json
{"id": "r1", "role": "user", "text": "Rotate the key alpha-1."}
{"id": "r2", "role": "assistant", "text": "Rotated to alpha-1."}
```

`id` is unique, has no whitespace, and is at most 128 characters. `text` is
required. `role` is optional and defaults to `unknown`; a role is nonempty, has
no whitespace, and is at most 128 characters.

### Span summaries

```json
{"spans": [
  {"id": "s1", "sources": ["r1", "r2"], "summary": "Rotated key alpha-1."},
  {"id": "s2", "sources": ["r3", "r4"], "summary": "Node beta-2 ready."}
]}
```

A bare list is also accepted. Sources are transcript ids in transcript order.
Each span's sources are contiguous, and the spans tile the prefix exactly:
every record before the verbatim tail, with no gap or overlap.

### Rolling checkpoints

```json
{"checkpoints": [
  {"through": "r2", "text": "Rotated key alpha-1."},
  {"through": "r4", "text": "Rotated key alpha-1; node ready."}
]}
```

A bare list is also accepted. Each `text` is the cumulative rolling summary
through that record. The evaluator uses the last checkpoint, which must end at
the last prefix record.

## Evidence markers

There is no evidence file. Markers are derived from the raw text of the prefix:
tokens of four to 1000 characters that contain a digit or one of `-`, `_`, `/`,
deduplicated in transcript order, capped at 200. The tail is excluded because
it is identical in both variants. This rule is a heuristic; use distinctive
markers in synthetic fixtures or an offline corpus built for the experiment.
Semantic recovery is out of scope.

## Checks

- The tail keeps at least one record and leaves a nonempty prefix.
- Transcript ids are unique.
- Every source names an existing record, appears once, and stays in order.
- Span sources are contiguous. Spans do not overlap, leave no gap, and cover
  every prefix record.
- Checkpoints are ordered, stay inside the prefix, and the last one ends at the
  last prefix record.
- Both prompts fit the same `--budget`. The evaluator pads and truncates
  nothing; a prompt over budget is an error.
- Both prompts end with the identical verbatim tail block.

## Report

The JSON report holds:

- `budget_chars`.
- `transcript`: `prefix_records`, `tail_chars` (the assembled tail block),
  and `tail_ids`.
- `evidence.total`: the number of derived markers.
- `folded`: `spans`, `prompt_chars`, `summary_hits`, `prompt_hits`.
- `rolling`: `through`, `prompt_chars`, `summary_hits`, `prompt_hits`.
- `comparison`: `summary_hit_delta` and `prompt_hit_delta`.
- `scope`: the lexical, no-answer-quality boundary.

`summary_hits` counts markers in the summary text alone. `prompt_hits` counts
markers in the assembled prompt, including framing and the shared tail. Because
the tail is identical, compare `summary_hits`; a hit rate is `summary_hits /
evidence.total`. The report gives aggregate counts, not the names of lost
markers.

## Demo

The synthetic fixture in `tools/folding-demo/` has ten records, four spans, and
three checkpoints. With `--tail 3` it derives seven markers. The span plan keeps
3 in its summaries and 5 in its prompt; the rolling plan keeps 1 and 4. The
deltas are +2 and +1, and the tail ids are `r8`, `r9`, `r10`.

## Limits

- Matching is exact, case-sensitive substring presence. It is not semantic
  recall and says nothing about answer quality.
- Evidence is derived by a token heuristic, not curated facts.
- Summaries are supplied; the evaluator creates none and never integrates with
  live memory.
- Input bounds: 8 MiB per JSON file, 64 MiB total transcript, 1 MiB per line,
  100000 records, 200 evidence markers of at most 1000 characters, and the prompt budget.
- The budget is a shared cap, not padding; the two prompts can differ in size.

## Tests

```sh
python3 tools/folding-test.py
```
