# Settings reference

Complete reference for `config.lsp` and environment variables. For setup
walkthroughs and examples, see [Configuration](configuration.md).

## File format

`config.lsp` defines `enchiridion.user:*enchiridion-config*` as a quoted list of
section keywords followed by `(key value)` entries:

```lisp
(in-package #:enchiridion.user)

(defparameter *enchiridion-config*
  '(:llm
    (:provider :opencode)
    :memory
    (:db nil)
    (:block-limits (:persona 8000))))
```

Use `t` / `nil` for booleans, quotes for strings, and unquoted numbers. Unknown
keys and mistyped numeric settings emit warnings on startup; verify key spelling
carefully.

## `:llm`

| Key | Default | Meaning |
| --- | --- | --- |
| `:provider` | auto-detect | Provider ID, or `:custom` for an unlisted endpoint |
| `:backend` | `:openai` | Protocol override (`:openai`, `:anthropic`, or an adapter ID) |
| `:base-url` | `nil` | Endpoint override |
| `:api-key-env` | `nil` | Env var holding the API key |
| `:model-primary` | `nil` | Conversation/tool model (unset uses provider default) |
| `:model-cheap` | `nil` | Memory summary/maintenance model (falls back to primary) |
| `:model-sleep` | `nil` | Background work model (falls back to primary) |
| `:model-critic` | `nil` | Critic model for evaluations (falls back to primary) |
| `:max-tokens` | `4096` (in example) | Max reply tokens (omitting removes OpenAI cap; Messages defaults to `4096`) |
| `:rotation-cooldown-seconds` | `300` | Cooldown in seconds after a rate-limit or quota failure before retrying a rotated model |
| `:mcp-servers` | `nil` | External MCP servers (list of plists with `:name` and `:url` or `:command`/`:args`) |
| `:adaptation-operator-channels` | `("cli")` | Channels whose DMs count as `ADAPT.md` operator evidence |
| `:providers` | shipped rows | List of provider rows to add or override by `:id` |
| `:providers-url` | `"https://models.dev/api.json"` | Catalog source URL |
| `:providers-ttl-seconds` | `86400` (in example) | Catalog cache TTL in seconds (omitting makes cache always stale) |
| `:models-ttl-seconds` | `86400` | Per-provider model list cache TTL in seconds |
| `:offline` | `nil` | Skip automatic catalog and model-list fetches |
| `:region` | `nil` | AWS Bedrock region (fallback: `AWS_REGION`, `AWS_DEFAULT_REGION`) |
| `:project` | `nil` | Google Vertex project (fallback: `GOOGLE_VERTEX_PROJECT`) |
| `:location` | `nil` | Google Vertex location (fallback: `GOOGLE_VERTEX_LOCATION`) |
| `:timeout` | `60` | HTTP request timeout in seconds |
| `:retries` | `2` | Retries on 429 and 5xx |
| `:cache-p`, `:cache-ttl`, `:betas` | `nil` | Handler-supported prompt caching and beta flags |
| `:headers`, `:query-params`, `:profile` | `nil` | Extra request pairs `(("K" "V"))` and dialect profile |

### Provider row keys (inside `:providers`)

Each row must have an `:id`. Operator rows override catalog and built-in rows
field by field.

| Keys | Meaning |
| --- | --- |
| `:id`, `:name` | Provider ID and display name |
| `:api`, `:profile` | Adapter (`:bedrock-invoke`, `:bedrock-messages`, `:vertex-anthropic`, etc.) and request profile |
| `:base-url`, `:api-key-env` | Endpoint URL and key env var name (or list of names) |
| `:model`, `:default-model`, `:models` | Selected model, fallback model, and static model list |
| `:headers`, `:query-params` | Extra request pairs `(("X-Route" "team-a"))` |
| `:region`, `:project`, `:location` | Cloud placement |
| `:max-tokens`, `:models-ttl-seconds` | Reply token cap and model cache TTL |
| `:cache-p`, `:cache-ttl`, `:betas`, `:timeout`, `:retries` | Request options (override `:llm` values) |
| `:auth-scheme`, `:auth-header`, `:chat-path`, `:models-path` | Auth (`:bearer`, `:api-key-header`, `:x-api-key`, `:query-param`, `:none`, `:aws-sigv4`, `:gcp-oauth`) and path overrides |
| `:max-tokens-field`, `:system-role`, `:reasoning-field` | Wire field name overrides |

## `:channels`

| Channel | Key | Default | Notes |
| --- | --- | --- | --- |
| `:cli` | `:enabled` | `t` | Reported in status; `serve` always builds the CLI channel |
| `:http` | `:enabled` | `nil` | Enable HTTP webhook under `serve` |
| `:http` | `:bind` | `"127.0.0.1"` | Non-loopback requires a bearer token |
| `:http` | `:port` | `8787` | Listen port |
| `:http` | `:token-env` | `"ENCHIRIDION_HTTP_TOKEN"` | Env var for bearer token (prefer over `:token`) |
| `:http` | `:token` | `nil` | Literal bearer token (avoid; use `:token-env`) |
| `:http` | `:max-body-bytes` | `65536` | Max request body size |
| `:discord` | `:enabled` | `nil` | Enable Discord DMs under `serve` |
| `:discord` | `:allowed-users` | `nil` | String user IDs, empty admits nobody |
| `:discord` | `:operator-user` | `nil` | Pinned allowed user, defaults to the sole allowed user |
| `:discord` | `:guild-id` | `nil` | Private server ID for [guild commands](channels.md#discord) |
| `:discord` | `:token-env` | `"DISCORD_BOT_TOKEN"` | Env var for the bot token |
| `:fluxer` | `:enabled` | `nil` | Enable Fluxer gateway under `serve` |
| `:fluxer` | `:allowed-users` | `nil` | List of allowed string user IDs (empty admits nobody) |
| `:fluxer` | `:operator-user` | `nil` | Private DM operator ID, defaults to the sole allowed user |
| `:fluxer` | `:public-voice` | `nil` | Public style guidance for rooms and guest DMs |
| `:fluxer` | `:token-env` | `"FLUXER_BOT_TOKEN"` | Env var for bot token |
| `:fluxer` | `:room-gate` | `nil` | Optional `(guild-id channel-id)` pair for the experimental mention-only room responder |
| `:fluxer` | `:room-debounce-seconds` | `nil` | Optional quiet period from 1 to 30 seconds before ambient room traffic wakes the bot; other values disable debounce |
| `:fluxer` | `:room-probe` | `nil` | Optional `(guild-id channel-id)` pair of strings; log the first matching human message without queuing it |
| `:discord`, `:fluxer` | `:dm-debounce-seconds` | `2` | Quiet window in seconds to coalesce a rapid burst of DMs from the same sender before starting a turn (`0` to `15`, `0` disables) |
| `:discord`, `:fluxer` | `:typing-wait-seconds` | `8` | Maximum wait for a typing sender before starting a burst or sending a ready reply (`0` to `30`, `0` disables) |
| `:discord`, `:fluxer` | `:outbound-typing` | `t` | Send periodic outbound typing indicators while working on a DM turn |
| `:discord`, `:fluxer` | `:max-mid-turn-messages` | `8` | Maximum `send-message` calls allowed per DM turn (`0` to `32`, `0` disables) |
| `:discord`, `:fluxer` | `:custom-status` | `t` | Publish a temporary public mood after replies |
| `:fluxer` | `:custom-status-user` | `nil` | Restrict updates to one allowed user and permit custom text |
| `:discord`, `:fluxer` | `:custom-status-ttl-seconds` | `300` | Status lifetime before clearing |
| `:discord`, `:fluxer` | `:custom-status-cooldown-seconds` | `60` | Minimum seconds between status changes (`0` disables) |

## `:sleep`, `:budget`, and `:sandbox`

| Section | Key | Default | Meaning |
| --- | --- | --- | --- |
| `:sleep` | `:enabled` | `t` | Run scheduled background ticks during `serve` |
| `:sleep` | `:interval-seconds` | `900` | Seconds between ticks (invalid values fall back to `900`) |
| `:sleep` | `:proactive` | `nil` | Allow the sleep agent to send DMs with `message-operator` |
| `:sleep` | `:proactive-channel` | `"fluxer"` | Outbound channel name for proactive DMs |
| `:sleep` | `:proactive-target` | `nil` | Optional pin for the verified operator DM channel ID |
| `:sleep` | `:proactive-interval-seconds` | `0` | Idle seconds before waking for a proactive check-in; `0` wakes on every idle tick, `nil` disables |
| `:sleep` | `:quiet-hours` | `nil` | `(start-hour end-hour)` on the operator's clock; `nil` disables |
| `:sleep` | `:utc-offset` | `nil` | Hours east of UTC (for example `-5` for EST); `nil` uses the local clock |
| `:sleep` | `:max-proactive-per-day` | `nil` | Optional 24-hour cap on proactive DMs; `nil` disables |
| `:sleep` | `:max-proactive-unanswered` | `nil` | Optional cap on unanswered proactive DMs before the operator replies; `nil` disables |
| `:budget` | `:max-tool-rounds` | `64` | Max tool rounds per interactive or sleep turn |
| `:budget` | `:max-tokens-per-tick` | `400000` | Background token cap per tick (`nil` disables) |
| `:budget` | `:max-tokens-per-day` | `40000000` | Rolling 24h token cap checked by background work (`nil` disables) |
| `:sandbox` | `:agent-uid` | `1000` | UID for agent/broker child processes when started as root |
| `:sandbox` | `:agent-gid` | `1000` | GID for agent/broker child processes when started as root |

## `:memory`

Keep the defaults unless you are tuning retrieval or T2 promotion. See
[Memory](memory.md) for how they work.

### Storage and prompt blocks

| Key | Default | Meaning |
| --- | --- | --- |
| `:db` | `nil` | SQLite path (unset uses `agents/default/memory.db`) |
| `:recent-turns` | `6` | Recent user/assistant turns included in each prompt |
| `:recent-window-chars` | `4000` | Character cap for recent turns |
| `:block-limits` | see below | Per-block character limits, merged by label |
| `:unlisted-block-limit` | `1200` | Character limit for any unlisted block |
| `:compaction-rebase-every` | `8` | Compaction passes between full rebuilds from raw turns |
| `:compaction-rebase-turns` | `24` | Raw turns read during a rebuild |

Default `:block-limits`: `(:persona 6000 :operator 1600 :world 3000 :adapt 1200
:session 400 :ledger 250 :bootstrap 300)`.

### Episodic retrieval and embeddings

| Key | Default | Meaning |
| --- | --- | --- |
| `:enabled` | `t` | Master switch for episodic log and retrieval |
| `:retrieve` | `t` | Inject retrieved context pack into user messages |
| `:capture` | `nil` | Save the scrubbed retrieval block and ranking for explicit inspection; non-root only |
| `:capture-entries` | `200` | Maximum retained capture records, also limited by the file byte cap |
| `:push` | `nil` | Unfinished proactive retrieval (leave `nil`) |
| `:push-max-fraction` | `0.5` | Context share reserved for push candidates |
| `:record-sleep` | `t` | Log sleep and compaction turns |
| `:pack-chars` | `4450` | Character budget for the retrieved context pack |
| `:min-pack-score` | `0.0` | Minimum retrieval score required to include a record in the context pack |
| `:scope-filter` | `nil` | When non-nil, filter learned state rows to the active channel/context scope |
| `:maintenance-batch` | `200` | Episodes scored per maintenance batch |
| `:graph-limit` | `20000` | Max lexical link rows loaded per retrieval |
| `:rerank` | `nil` | Use `:model-cheap` to rerank top 30 candidates per turn |
| `:parameters` | `nil` | Override retrieval weights and decay parameters |
| `:embed` | `nil` | Add dense vector search fused with BM25 |
| `:embed-model` | `"text-embedding-3-small"` | Embedding model |
| `:embed-dimensions` | `512` | Embedding vector dimensions |
| `:embed-base-url` | `"https://api.openai.com/v1/"` | Embedding API base URL |
| `:embed-key-env` | `"OPENAI_API_KEY"` | Env var for embedding API key |

### T2 claim derivation and promotion gates

T2 does not retry a request that hits its deadline within the same batch.
Enchiridion closes the connection, but the provider may still charge for the
request. To stop scheduled T2 calls without turning off episodic logging or
retrieval, set `(:t2-enabled nil)` under `:memory`.

T2 derives conversation and tool turns only. Sleep and compaction turns and
saved memories are skipped: the utility pairs, the preflight, and the
deriver's earlier-turn context treat them as non-content too, so deriving them
spends tokens on rows no gate scores.

A derivation prompt carries at most 20,000 characters of a conversation turn
and 4,000 of a tool result. Replies are cached for a day under their prompt and
model, so a retried candidate does not pay twice for the same body, and a reply
cut at `:t2-deriver-max-tokens` keeps the complete claims before the cut. Both
T2 caps count output tokens at four times input, which is roughly what
providers charge for them. Extraction requests at most eight durable facts in
compact JSON tuples rather than repeating field names for every fact. The
default reply cap is 1,280 tokens, including reasoning where the provider counts
it against the cap. The default daily allowance is 125,000 weighted tokens,
equivalent to 31,250 output
tokens before accounting for input. Scheduled batches reserve room before
starting calls. Provider charges for failed or timed-out calls may not appear in
reported usage. A capped reply with no complete fact is reported as skipped;
the original episode stays stored and other episodes continue. That failure is cached
for a day, keyed by prompt, model and reply cap, to avoid paying for the same
failed extraction each tick. Reservations include retries and the full reply
cap. Manual `memory build` calls are not admission-gated, but their usage counts
toward the scheduled allowance.

| Key | Default | Meaning |
| --- | --- | --- |
| `:t2-enabled` | `t` | Allow scheduled T2 promotion passes |
| `:t2-interval-seconds` | `21600` | Normal interval between passes |
| `:t2-frozen-interval-seconds` | `604800` | Slowdown interval while quarantined |
| `:t2-episode-threshold` | `200` | New episodes that trigger a pass early |
| `:t2-max-episodes-per-tick` | `25` | Episodes derived per tick |
| `:t2-max-tokens-per-pass` | `125000` | Rolling 24h cap for T2, cost-weighted (output counts 4x) |
| `:t2-deriver-max-tokens` | `1280` | Max tokens per derivation call |
| `:t2-deriver-deadline-seconds` | `15` | Wall-clock limit per derivation HTTP request (positive integer) |
| `:t2-deriver-model` | `nil` | Derivation model (unset uses `:model-cheap`; when that is unset too, the primary model, and a warning says so) |
| `:t2-deriver-concurrency` | `4` | Concurrent derivation calls |
| `:t2-max-tokens-per-episode` | `16000` | Cost gate: max cost-weighted tokens per derived episode (output counts 4x) |
| `:t2-writes-per-episode` | `8` | Cost gate: max claims per derived episode |
| `:canaries` | `:built-in` | Shipped smoke checks, or custom list (`:name`, `:family`, `:cue`, `:expect`, `:stale`) |
| `:canary-min-families` | `3` | Required canary families (built-ins cover `retrieval`, `update`, `tail`; `safety` remains available for operator canaries) |
| `:gate-margin` | `0.05` | Minimum mean utility gain |
| `:gate-min-n` | `100` | Minimum non-tied utility pairs |
| `:gate-alpha` | `0.05` | One-sided sign test significance threshold |
| `:gate-pack-chars` | `nil` | Override the utility pack budget; `nil` uses `:pack-chars` |
| `:utility-max-tasks` | `400` | Max Q&A pairs scored in utility gate |
| `:tail-rarity-fraction` | `0.10` | Rarest fraction of eligible answers sampled |
| `:tail-min-n` | `50` | Minimum tail sample size (capped at `400`) |
| `:tail-margin` | `0.02` | Maximum allowed recall drop on rare answers |
| `:precision-min` | `0.8` | Minimum passing fraction of checked promotions |
| `:precision-window` | `20` | Recent promotions counted for precision |
| `:precision-min-checked` | `5` | Minimum checked promotions before enforcing precision |
| `:quarantine-max` | `0.5` | Max fraction of quarantined candidates before freeze |
| `:quarantine-window` | `20` | Recent candidates counted for quarantine rate |
| `:quarantine-min-candidates` | `5` | Minimum candidates before enforcing quarantine rate |

## Environment variables

| Variable | Meaning |
| --- | --- |
| `ENCHIRIDION_CONFIG` | Explicit path to `config.lsp` (must be absolute and root-owned when running as root) |
| `ENCHIRIDION_HOME` | State root containing `agents/default/` and `run/` (defaults to working directory) |
| `ENCHIRIDION_CANARY_APPROVALS` | Directory for approved T2 canaries (Docker sets this under the state root) |
| `ENCHIRIDION_SOURCE` | Installed source root (also searched for `config.lsp` and `.env`) |
| `ENCHIRIDION_SBCL` | SBCL binary for broker and plugin verification children |
| `ENCHIRIDION_GIT` | Git binary (defaults to `git` on `PATH`) |
| `ENCHIRIDION_PROVIDERS_PATH` | Override catalog cache path (default: `run/providers.json`) |
| `ENCHIRIDION_HIDEPID` | Container `/proc` remount option (default `2`; `0` skips remount) |
| `ENCHIRIDION_REQUIRE_HIDEPID` | Set `1` to make a failed `/proc` remount fatal |
| `ENCHIRIDION_HTTP_TOKEN` | Default HTTP webhook bearer token |
| `DISCORD_BOT_TOKEN` | Default Discord bot token |
| `ENCHIRIDION_LOG_FILE` | Readable service log for Discord `/logs` |
| `ENCHIRIDION_LOG_LEVEL` | Override log level (`debug`, `info`, `warn`, `error`) |
| `ENCHIRIDION_AGENT_HOME` | Home directory (`HOME` and XDG base) passed to the unprivileged broker child |
| `ENCHIRIDION_AGENT_PATH` | `PATH` passed to the unprivileged broker child |
| `ENCHIRIDION_OAUTH_STORE` | Path to the OAuth credential store file |
| `FLUXER_BOT_TOKEN` | Default Fluxer bot token |

## Compose interpolation variables

`compose.yml` reads these optional variables from `.env` or the shell:

| Variable | Default | Meaning |
| --- | --- | --- |
| `ENCHIRIDION_IMAGE` | `enchiridion:0.1.0` | Image name and tag |
| `ENCHIRIDION_BUILD_TARGET` | `runtime` | Dockerfile build target (`runtime`, `nix-runtime`, `nix-browser-client`, `browser-worker`) |
| `ENCHIRIDION_PORT` | `8787` | Host loopback port mapped to container port `8787` |
