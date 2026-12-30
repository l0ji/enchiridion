# Channels

Channels are how messages reach the agent: the terminal REPL, an HTTP webhook,
or Discord and Fluxer direct messages. Under `serve`, the supervisor runs each enabled
channel on its own thread and restarts it after 1 second if it exits (unless it
reports `:unavailable`, like the terminal channel without a TTY).

Enable channels in `config.lsp` under `:channels` (see
[Configuration](configuration.md#channels)), or turn one on for a single run
with `--channel http`, `--channel discord`, or `--channel fluxer`.

## Attachments

```sh
enchiridion ask --attach chart.png --attach notes.pdf 'Do the totals agree?'
```

Attach up to eight files, 16 MiB total per turn (UTF-8 text files up to 256 KiB each), including screenshots.
Claude images are limited to 10 MB after base64 encoding, or 5 MB on Bedrock.
Discord and Fluxer accept uploads from their own attachment CDNs in authorized
DMs. The harness keeps file bytes in memory,
not in the conversation database. Recent turns can reuse them on the same
route for up to 30 minutes, subject to eviction. HTTP routes last one turn.
The model provider receives supported files, and replies may quote them.

Run `enchiridion providers refresh` to update a catalog that predates media
support. For an unlisted model, set
`:providers ((:id :custom :models ((:id "vision" :input-kinds (:text :image)))))`
in `config.lsp` alongside the provider's connection settings. Unknown models
receive text only. Unsupported inputs become a notice, not a download link.

| Adapter | Inputs when supported by the model |
| --- | --- |
| OpenAI Chat | Text, Images, PDF, WAV, MP3 |
| OpenRouter | Text, Images, PDF, audio, video |
| Anthropic Messages, including Bedrock and Vertex | Text, Images, PDF |

See [Browser](browser.md) for web pages and screenshots.

## Terminal

`enchiridion chat` runs the interactive REPL (`enchiridion>`).

- Slash lines (`/help`, `/stop`, `/quit`, `/who`, or `/<command>`) run commands.
- A single bare word that matches a command prints a slash hint instead of
  sending a turn to the model. Two or more words are always sent to the agent.
- You can keep typing while the agent works. Extra lines can join the active
  turn or queue for the next one. A follow-up sent within 30 seconds of a reply
  can reuse its completed work. The agent can leave a message unanswered.
- `/stop` cancels the active turn. `Ctrl-C` cancels the current line or turn.
  `/quit` cancels and exits; `Ctrl-D` lets pending work finish before exiting.

When `serve` runs without a TTY (for example, in Docker), the terminal channel
marks itself `:unavailable` and stays down.

## HTTP webhook

Enable `:http` in `config.lsp` or pass `--channel http --bind 0.0.0.0 --port
8787` to `serve`. Defaults are `127.0.0.1:8787` and token variable
`ENCHIRIDION_HTTP_TOKEN`.

Loopback listeners do not require a bearer token; non-loopback listeners refuse
to start without one. Generate a token with `openssl rand -hex 32` and put it in
`.env`.

### Routes

```sh
url=http://127.0.0.1:8787
auth="Authorization: Bearer $ENCHIRIDION_HTTP_TOKEN"
id=$(curl -fsS -H "$auth" -H 'Content-Type: image/png' --data-binary @chart.png \
  "$url/attachment" | jq -r .id)
curl -fsS -H "$auth" --json "{\"attachments\":[\"$id\"],\"text\":\"Describe this chart.\"}" "$url/message"
```

`attachments` also works with `follow_up_to`. Text is optional with an
attachment. If the webhook returns busy, retry with the same IDs.

All responses are JSON. Errors return `{"ok":false,"error":"..."}` (except
degraded `/health`, which returns the full health object with `ok:false`).

| Method & Path | What it does |
| --- | --- |
| `POST /attachment` | Upload raw bytes with `Content-Type` and `Content-Length`. Returns `201` and a single-use ID valid for five minutes. |
| `POST /message` | Runs one synchronous turn. Body: `{"text": "...", "author": "optional"}` (`author` defaults to `"webhook"`). Requires `Content-Type: application/json`, max 64 KiB (configurable via `:max-body-bytes`). Returns `503` with `Retry-After: 1` if another turn is in flight. |
| `GET /health` | Returns `200` when ready, `503` if an enabled channel is down, an enabled heartbeat died, or no supervisor is running. |
| `GET /usage` | Returns token ledger rows (`count`, `rows`), oldest first. Optional `?limit=N` (default `50`, max `1000`). |

The webhook is for trusted clients only. Omit `author` for the private agent.
An explicit ID other than `webhook` selects that person's text-only chat.
A bridge must supply a stable platform ID, not a user-editable name. The
webhook does not verify who owns that ID. Never give its token to guests.

### Follow-ups

Generate a new secret key for each turn with `openssl rand -hex 32`. Keep it
private. Follow-ups are for private agent turns. All
requests still use the usual HTTP authentication. Send `follow_up_to` on a
separate connection while the original synchronous request is open.

| Body fields in addition to `text` | Result |
| --- | --- |
| `turn_key` | Start a synchronous turn that can accept follow-ups. |
| `follow_up_to` | Join the open turn with this key. `202` means it was accepted; read the combined answer from the original request. |
| `reply_to` | Start a new synchronous turn using the latest keyed reply's work if it is available. Reuse is one-time and expires after 30 seconds. May include a new `turn_key`. |

One open turn can accept four follow-ups totaling up to 16,000 characters. A
`409` includes a `code`: `turn_pending` means retry shortly, `turn_closed` or
`unknown_turn` means send a new turn, and `turn_full` means it cannot take more.
Never reuse a `turn_key` for a different turn. Unkeyed requests still get
`503` with `Retry-After` while the agent is busy.

### Example

```sh
token=$(sed -n 's/^ENCHIRIDION_HTTP_TOKEN=//p' .env)
curl -sS -X POST http://127.0.0.1:8787/message \
  -H "Authorization: Bearer $token" \
  -H "Content-Type: application/json" \
  -d '{"text":"List the open ports."}'
```

`POST /message` returns the reply and summed token usage across all tool rounds:

```json
{
  "reply": "...",
  "usage": {
    "model": "deepseek-v4.1-flash",
    "input": 10,
    "output": 5,
    "cache-read": 0,
    "cache-write": 0,
    "rounds": 2,
    "total": 15
  }
}
```

`GET /health` returns readiness and diagnostics:

```json
{
  "ok": true,
  "ready": true,
  "uptime": 812,
  "reasons": [],
  "channels": [{"name": "http", "state": "live", "enabled": true}],
  "heartbeat": {
    "enabled": true,
    "alive": true,
    "requested": false,
    "ticks": 3,
    "last-tick": 1794966000,
    "ok": true,
    "running": false,
    "report": "idle"
  },
  "assertion_deriver": true,
  "persistence": {"failures": 0, "last": null},
  "providers": {"state": "done", "report": ""},
  "writes": {"ok": true, "report": "", "age": 0}
}
```

*(Read/write socket timeout is 5 seconds; shutdown drains in-flight turns for up
to 6 seconds.)*

## Discord

1. Create a dedicated bot and install it in a private server with the `bot`
   and `applications.commands` scopes. Leave the Interactions Endpoint URL
   empty so commands arrive over the gateway. DMs and DM typing do not require
   the privileged Message Content intent. Ordinary server messages are ignored.
2. Put `DISCORD_BOT_TOKEN=...` in `.env`. Enable Developer Mode in Discord to
   copy your user ID and server ID. Add this under `:channels` in `config.lsp`:

   ```lisp
   (:discord
    (:enabled t)
    (:allowed-users ("123456789012345678"))
    (:guild-id "234567890123456789")
    (:token-env "DISCORD_BOT_TOKEN")
    (:custom-status t)
    (:custom-status-ttl-seconds 86400)
    (:custom-status-cooldown-seconds 60))
   ```

3. Run `enchiridion serve` and DM the bot. Only the explicit `:operator-user`
   (or sole `:allowed-users` entry) can run slash commands or start private
   operator turns. Set `(:open-dms t)` to let anyone DM the bot for isolated
   text-only replies (separate per-person memory, no tools or operator context)
   while keeping all slash commands restricted to the operator. Startup
   registers all commands globally for bot DMs (`contexts: [1]`,
   `integration_types: [0]`, `default_member_permissions: "0"`), and with
   `:guild-id` set registers only `/ask`, `/recall`, `/digest`, and `/stop` in
   that guild (also with `default_member_permissions: "0"`).

### Commands

`/ask`, `/recall`, and `/digest` use the agent and post in the channel.
**Anyone who can read that channel can see the reply**, including answers
based on private memory or files. Use a DM or `/ask ephemeral:true` for a
private reply. Ephemeral controls Discord visibility, not conversation storage.

Other commands reply only to you. Long reports arrive as `output.txt`.

| Purpose | Commands |
| --- | --- |
| Runtime | `/health`, `/doctor`, `/version`, `/pause`, `/resume`, `/reload`, `/heartbeat`, `/channels`, `/stop-if-idle` |
| Providers | `/usage`, `/budget`, `/providers`, `/router`, `/secrets`, `/config` |
| Work | `/paperclips`, `/tasks`, `/tools`, `/skills`, `/quarantine` |
| Read-only | `/memory`, `/blocks`, `/identity`, `/sessions`, `/journey`, `/context` |
| Controls | `/stop` cancels the current Discord turn. `/presence` shows, sets, or clears the public status. `/quiet` overrides proactive quiet hours until restart. |
| Files | `/backup` takes a new name under the agent's `backups/` (refused in root-supervisor containers; stop and run `enchiridion backup` offline there). `/logs` reads the file named by `ENCHIRIDION_LOG_FILE`. |

### Switching from Fluxer

Leave Fluxer enabled and `:sleep`'s `:proactive-channel` set to `"fluxer"`
while testing. Check DMs, bursts, uploads, typing, mid-turn messages, silence,
status and command visibility. After a successful DM, set `(:proactive-channel
"discord")` under `:sleep` and restart. Verify proactive delivery before
setting `(:enabled nil)` under `:fluxer`. A guild command never sets the DM
target.

## Fluxer

By default Fluxer answers **1-on-1 direct messages only** from users on
`:allowed-users`. Bots and unlisted users do not trigger turns.

### Setup

1. Create a bot and put `FLUXER_BOT_TOKEN=...` in `.env`.
2. Add your numeric Fluxer user ID (not username) to `config.lsp`:

   ```lisp
   (:fluxer
    (:enabled t)
    (:allowed-users ("123456789012345678"))
    (:operator-user "123456789012345678"))
   ```

3. Start `enchiridion serve --channel fluxer` and send the bot a direct message.

Pin `:operator-user` before adding guests. Without a pin, a sole allowlisted
user gets the private agent. With multiple users and no pin, or a pin outside
the allowlist, everyone gets guest replies. `:custom-status-user` does not
select the private agent. Proactive sends require a recorded DM from the
current operator, even with `:proactive-target` set.

Guest DMs and rooms use `:public-voice` and have no access to the operator's
files, tools, work or conversations. Rooms never receive private chat history.

Private chats use the primary model and ordinary conversation turns. Each
person has a separate note and history. Only the local CLI can clear them:
`enchiridion forget fluxer 123` or `/forget fluxer 123` in the REPL.
Linked accounts share the same history and are cleared together.

To recognize someone across accounts,
list their public name and IDs under the optional top-level `:people` section:

```lisp
:people
("Sam" :human (:fluxer "123") (:http "discord:456"))
("Finch" :bot (:fluxer "789"))
```

The first account holds the shared history. Matching names alone never link
accounts. Fluxer bots must be named here and allowlisted. They must mention
the agent in rooms. Consecutive bot turns are ignored until a human speaks.

To check room delivery without enabling room turns, add `(:room-probe ("guild-id"
"channel-id"))` to `:fluxer` with that room's numeric IDs as strings. Give the
bot permission to view the room, restart the channel, then post as a human.
The first matching message logs `room probe received a human message`. The
probe keeps no message text and sends no reply.

For a mention-only pilot, set `(:room-gate ("guild-id" "channel-id"))` for
one room. Use a disposable bot first. Only `:allowed-users` can contribute to
the batch or wake the bot. A direct user mention in Fluxer's message metadata
wakes it; text that looks like a mention does not. The room keeps up to eight
short messages in memory, accepts at most one wake every 15 seconds, and stops
after 32 model attempts per channel instance. By default, ambient messages wait
for a mention. Set `(:room-debounce-seconds 5)` to wake after a quiet period
without a mention. The delay accepts 1 to 30 seconds; sustained chatter cannot
extend the debounce past 60 seconds. Actual replies still wait for the worker.

Room batches go to the configured cheap model with the public prompt. The
responder gets no tools, agent files, DM context, or transcript store. Only its
numeric token usage goes into the usage ledger. Replies disable mentions. Room inference shares the channel worker and has
a 30-second deadline. A pause drops ambient text that has not triggered a wake;
already queued room batches drain. A restart drops pending room text. Only operator
DMs use the normal agent.

## DM behavior on Discord and Fluxer

- **Feedback:** Each channel queues up to 32 messages on one turn worker.
  The agent uses typing indicators, not reactions. If inference fails, it sends
  a short chat message without provider errors or credentials.
- **Burst coalescing and follow-ups:** Rapid bursts of small DMs from the same
  sender wait through a brief quiet window (`:dm-debounce-seconds`, default `2`,
  extended while typing up to `:typing-wait-seconds`) so they enter a single
  turn together. Additional messages arriving while the agent works can also
  join the active turn. A message after the reply is released starts its own
  turn. For 30 seconds after sending, the next turn in that DM can reuse the
  last reply and its tool results instead of repeating the work. Replies to
  several messages link to the first one.
- **Typing (inbound & outbound):** While working on a DM turn, the bot sends
  periodic outbound typing indicators (`POST /channels/{id}/typing`) when
  `:outbound-typing` is enabled (default `t`). Inbound: if the sender is typing
  when a burst or answer is ready, the bot waits up to `:typing-wait-seconds`
  (default `8`) for another message to join. A typing signal expires after eight
  seconds without an update. Set `:typing-wait-seconds` to `0` to disable the
  inbound wait, or `:outbound-typing nil` to disable outbound typing.
- **Mid-turn messages:** During a DM turn, the agent can call `send-message`
  (up to `:max-mid-turn-messages`, default `8`) to acknowledge longer work,
  share progress updates, or send multiple short messages in sequence instead of
  waiting until the final model call. If it has already said everything via
  `send-message`, it can finish with `[enchiridion:no-reply]` without posting a
  duplicate final message.
- **Silence:** The agent can choose not to reply to a DM. It still records the
  incoming message. An empty model response without that decision counts as
  a failed turn.
- **Reply links:** The first chunk of a reply links to the original DM without
  notifying its author as a mention. If the original message is gone, the bot
  sends the reply without the link.
- **Chunking:** Long replies split cleanly at paragraph/line breaks to stay
  within 2,000 UTF-16 code units, repeating fenced code block markers across
  chunks.

### Custom status

The agent can propose a short public status. Updates are rate-limited and
expire after five minutes by default. Set `:custom-status nil` on either
channel to disable them. Discord's `/presence` command uses the same limits:
one line, at most 128 characters, with checks for sensitive text and secrets.
