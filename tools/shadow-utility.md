# Shadow utility replay

Run on a disposable copy of a SQLite backup, from the repository root:

```sh
nix develop -c sbcl --no-userinit --no-sysinit --script \
  tools/shadow-utility.lisp /tmp/replay.db 2 4450
```

The arguments are the backup copy, a candidate generation distinct from live,
and the deployment pack budget in characters. Omit the budget to use the shipped
production default. The replay uses shipped retrieval settings and disables
embedding and model reranking. It does not write gate results or promote.

Without a probe file, the tool reports the historical source-rank proxy for raw
history, live, and candidate. This mode is diagnostic and not held out.

To check rendered evidence instead, pass a fourth argument with tab-separated
rows: `session`, `channel`, `cue`, `expected evidence`, with no header. Lines
starting with `#` are ignored. Pick short, distinctive evidence phrases from
records that predate the cue; do not repeat the expected phrase in the cue.
Freeze the probes before comparing variants and keep them outside the repository
if they contain private text. The score is a case-insensitive phrase hit in the
rendered pack. It does not measure paraphrase equivalence or answer quality.
