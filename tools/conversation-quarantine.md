# Conversation quarantine

Validate a Codex preview or a session-fork export without creating anything:

```sh
python3 tools/conversation-quarantine.py preview.jsonl
```

Create a new mode-0600 SQLite archive to keep the text and source metadata:

```sh
python3 tools/conversation-quarantine.py preview.jsonl --output quarantine.db
sqlite3 -readonly quarantine.db 'select id, session, role from quarantined_turns;'
```

Only text from user and assistant turns is accepted. The archive does not have
an `episodes` table and is not connected to the agent, retrieval, or T2. Source
metadata describes the original record; it grants no authority. The destination
must not exist. Invalid or over-limit input leaves no destination file.
