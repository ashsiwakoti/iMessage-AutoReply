# imessage-reply-gate

A safety-first auto-reply **gate** for iMessage on macOS. It does **not** blindly
answer every text. Each incoming message is classified by **Claude Opus 4.8**
into three sensitivity levels, and only the safe ones are ever auto-answered:

| Level | What it means | What happens |
|-------|---------------|--------------|
| 🟢 **GREEN** | casual / logistical / simple ("what time?", "send the address", "lol") | **auto-reply — but only to contacts on your allow-list** |
| 🟡 **YELLOW** | personal, emotional, scheduling-with-stakes, money, school/work, anything needing your context | **draft only** (saved for review) + a notification |
| 🔴 **RED** | conflict, romance, sexual, legal, medical, financial, family drama, anger, threats, emergencies, or **unknown senders** | **notify only — never auto-reply** |

The same model (Opus 4.8) both classifies the message and drafts the reply in
your texting style. The Anthropic API is called with the Python standard library
(`urllib`) — there is no SDK to install.

## Why it's safe to run

- **Two master switches, both default OFF.** `ENABLED` (does nothing unless
  `true`) and `DRY_RUN` (classify + log what it *would* do, never send).
- **Only GREEN auto-sends**, and only to handles on an explicit **allow-list**.
  An empty allow-list means nobody is auto-replied to — everything becomes a
  draft or notification.
- **Unknown senders are never auto-replied to.**
- **The classifier is the gate and it fails closed.** Only GREEN may carry
  `auto_send=true`; any API/parse error or model refusal fails safe to RED.
- **Read-only.** The Messages database is opened in SQLite immutable read-only
  mode — the tool never writes to or locks `chat.db`.
- **Never replies to your history.** The first run baselines a watermark to your
  newest message; the watermark advances only *after* a pass acts, so a crash
  re-reads rather than skips. Crash recovery is therefore *at-least-once*: a
  SIGKILL partway through a pass can re-send the last message on the next run.
  An empty/corrupt watermark **fails closed** (refuses to run) rather than
  replaying history, and a single-instance lock stops a `watch` + manual `run`
  from double-sending.
- **`DRY_RUN` still advances the watermark.** Dry-run never sends, drafts, or
  notifies, but it *does* move the watermark past every message it classifies.
  So when you flip `DRY_RUN="false"`, the gate acts only on messages received
  *after* the switch — it does not retro-act on what you watched during the trial.
- **Cost ceiling.** At most `MAX_PER_PASS` messages (default 50) are classified
  per pass; the rest roll to the next pass, so a flood can't run up the API bill.

## Requirements & limits

- **macOS only, and the Mac must be awake.** It reads `~/Library/Messages/chat.db`
  and sends via the Messages app (AppleScript). This is not possible on iOS or
  in the cloud — there is no iPhone-only or server path for an iMessage gate.
- Python 3 (built into macOS). No third-party packages.
- An Anthropic API key.

## Quick start

```sh
git clone <your-fork-url> iMessage-AutoReply
cd iMessage-AutoReply

cp config/config.example.sh config/config.sh
# edit config/config.sh: add ANTHROPIC_API_KEY and your ALLOWLIST,
# keep ENABLED="false" and DRY_RUN="true" to start.

bin/imessage-reply-gate status   # check config + Full Disk Access
bin/imessage-reply-gate run      # first run baselines; later runs classify
```

Full instructions — including the **Full Disk Access** and **Automation**
permissions macOS requires — are in [`docs/SETUP.md`](docs/SETUP.md).

## Usage

```
imessage-reply-gate run      # process new inbound messages once
imessage-reply-gate watch    # loop run every WATCH_INTERVAL seconds
imessage-reply-gate status   # show switches, watermark, recent activity
```

## Layout

```
bin/imessage-reply-gate    orchestrator (run / watch / status)
lib/read_messages.py       read-only chat.db reader (handles attributedBody)
lib/classify.py            Opus 4.8 sensitivity gate + reply drafter
config/config.example.sh   committed template (placeholders only)
config/config.sh           your real config — gitignored, never committed
launchd/…plist.template    optional background agent
tests/test_gate.sh         offline test (synthetic chat.db + stubbed model)
docs/SETUP.md              full setup, incl. Full Disk Access
```

Runtime state (watermark, drafts, log) lives outside the repo under
`~/.local/state/imessage-reply-gate/` (XDG).

## Tests

```sh
tests/test_gate.sh
```

Builds a synthetic `chat.db` and stubs the classifier to prove the gating
offline — no Mac, network, or API key needed: GREEN+allow-list+dry-run,
GREEN-from-stranger→draft, YELLOW→draft, RED→notify, the disabled guard, the
watermark advance, `attributedBody` decoding, and the fail-safe-to-RED path.

## Security

`config/config.sh` holds your API key and is gitignored; only
`config.example.sh` (placeholders) is committed. The repo is public — keep your
real key in `config/config.sh` and never commit it.

## License

[MIT](LICENSE)
