# Setup

A complete walkthrough for running `imessage-reply-gate` on your Mac. Plan on
~10–15 minutes; most of it is granting two macOS permissions.

> **This is a Mac-only tool, and the Mac must be awake to do anything.** It
> reads `~/Library/Messages/chat.db` and sends through the Messages app via
> AppleScript — neither is possible on iOS or in the cloud. When the Mac sleeps
> or is off, the gate pauses and safely resumes (catching up via the watermark)
> when it wakes.

## 0. Requirements

- A Mac signed into iMessage (the Messages app works with your account).
- Python 3 (preinstalled on macOS). No third-party packages — the API is
  called with the standard library (`urllib`).
- An Anthropic API key: <https://console.anthropic.com/>.

## 1. Get the repo

```sh
git clone <your-fork-url> iMessage-AutoReply
cd iMessage-AutoReply
```

## 2. Grant Full Disk Access (required to read chat.db)

macOS protects `~/Library/Messages/chat.db`. The program that runs the gate
needs **Full Disk Access**:

1.  Open **System Settings → Privacy & Security → Full Disk Access**.
2.  Click **+** and add the app that will run the tool:
    - If you'll run it from **Terminal**, add `/Applications/Utilities/Terminal.app`
      (or iTerm).
    - If you'll run it as the **launchd agent**, you may also need to add the
      runner; start with Terminal for testing.
3.  Toggle it **on**.
4.  **Quit and reopen Terminal** — the permission only applies to newly
    launched processes.

Verify:

```sh
bin/imessage-reply-gate status
```

The `chat.db` line should say `(found)`. If it says `(MISSING — need Full Disk
Access)`, the permission didn't take — re-check step 2 and restart Terminal.

## 3. Grant Automation access to Messages (required to send)

The first time the tool sends a message, macOS shows a prompt:
**“Terminal” wants to control “Messages.”** Click **OK / Allow**.

You can also pre-grant it under **System Settings → Privacy & Security →
Automation** once it appears there. Until this is allowed, sends fail — but the
tool fails safe: it saves a draft and notifies instead of dropping the message.

## 4. Configure

```sh
cp config/config.example.sh config/config.sh
$EDITOR config/config.sh
```

Set, at minimum:

- `ANTHROPIC_API_KEY` — your real key. **`config/config.sh` is gitignored and
  must never be committed.**
- `ALLOWLIST` — the handles allowed to receive automatic GREEN replies, exactly
  as they appear in Messages (E.164 phone numbers like `+15551234567`, or
  iMessage emails). An empty list means *nobody* is auto-replied to — everything
  becomes a draft.

Leave the master switches at their safe starting point:

- `ENABLED="false"` until you're ready.
- `DRY_RUN="true"` so the first runs only log what they *would* do.

## 5. First run (baseline)

```sh
# Flip ENABLED="true" in config.sh, keep DRY_RUN="true".
bin/imessage-reply-gate run
```

The very first run **baselines the watermark to your newest message** and
processes nothing, so it can never reply to your message history. Run it once
more after you receive a new text and read the log:

```sh
bin/imessage-reply-gate status
cat ~/.local/state/imessage-reply-gate/gate.log
```

You'll see `DRY_RUN would SEND/DRAFT/NOTIFY ...` lines. Watch these for a while
and confirm the GREEN/YELLOW/RED calls match your judgment.

## 6. Go live

When you trust it, set `DRY_RUN="false"` in `config/config.sh`. Now:

- GREEN + allow-listed → an automatic reply is sent.
- GREEN from anyone else, and all YELLOW → a draft is saved
  (`~/.local/state/imessage-reply-gate/drafts.jsonl`) and you get a notification.
- RED / unknown → notification only, never an auto-reply.

## 7. (Optional) Run continuously in the background

`watch` loops `run` every `WATCH_INTERVAL` seconds:

```sh
bin/imessage-reply-gate watch
```

To run it as a login agent:

```sh
cp launchd/com.example.imessage-reply-gate.plist.template \
   ~/Library/LaunchAgents/com.example.imessage-reply-gate.plist
# edit the copy: replace __REPO_ROOT__ with this repo's absolute path
launchctl load ~/Library/LaunchAgents/com.example.imessage-reply-gate.plist
```

Stop it with `launchctl unload ~/Library/LaunchAgents/com.example.imessage-reply-gate.plist`.

> The agent only runs while the Mac is awake. For closer-to-24/7 coverage, keep
> the Mac plugged in and prevent sleep (e.g. `caffeinate -s`, or Energy/Battery
> settings), or dedicate an always-on Mac.

## Runtime state

Everything the tool writes lives outside the repo, under
`~/.local/state/imessage-reply-gate/` (XDG):

- `watermark` — the last processed message ROWID.
- `drafts.jsonl` — saved drafts awaiting your review.
- `gate.log` — activity log.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `status` shows chat.db `(MISSING)` | Grant Full Disk Access (step 2) and restart Terminal. |
| Sends never arrive | Allow Automation control of Messages (step 3); check `gate.log` for `SEND FAILED`. |
| Nothing happens at all | `ENABLED` must be exactly `true`; check `status`. |
| It replied to something sensitive | It shouldn't — only GREEN auto-sends. File the message text; tune the prompt in `lib/classify.py`. Keep `DRY_RUN=true` while tuning. |
| Replies don't sound like me | Edit the style guidance in `lib/classify.py` (`SYSTEM_PROMPT`). |

## Running the tests

```sh
tests/test_gate.sh
```

This builds a synthetic `chat.db` and a stubbed classifier — no Mac, network,
or API key required — and verifies the gating end-to-end.
