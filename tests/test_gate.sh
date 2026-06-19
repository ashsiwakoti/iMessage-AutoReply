#!/usr/bin/env bash
# Offline test for the reply gate.
#
# Builds a synthetic chat.db and runs bin/imessage-reply-gate with a STUBBED
# classifier and stubbed send/notify commands, so it proves the GATING logic
# end-to-end without macOS, AppleScript, or any network/API call.
#
# Cases covered:
#   * GREEN + allow-list + DRY_RUN  -> "would SEND", nothing sent
#   * GREEN from a stranger         -> draft (+notify), never auto-sent
#   * YELLOW                        -> draft (+notify)
#   * RED                           -> notify only
#   * ENABLED=false guard           -> does nothing, watermark untouched
#   * watermark advance             -> second pass reprocesses nothing
#   * attributedBody decode         -> NULL-text message still routed (a SEND)
#   * classifier fail-safe to RED   -> real classify.py with an unreachable API
#   * gate enforcement unit         -> only GREEN may auto_send

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$REPO_ROOT/bin/imessage-reply-gate"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
fail() { echo "  FAIL: $*"; exit 1; }
ok()   { echo "  ok: $*"; PASS=$((PASS + 1)); }
assert_eq() { [ "$1" = "$2" ] || fail "$3 (got '$1', want '$2')"; }
count_lines() { [ -f "$1" ] && grep -c . "$1" || echo 0; }

# --- synthetic chat.db -----------------------------------------------------
CHATDB="$TMP/chat.db"
python3 - "$CHATDB" <<'PY'
import sqlite3, sys
db = sys.argv[1]
c = sqlite3.connect(db)
c.executescript("""
CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
CREATE TABLE message (
  ROWID INTEGER PRIMARY KEY,
  text TEXT,
  attributedBody BLOB,
  handle_id INTEGER,
  is_from_me INTEGER,
  date INTEGER
);
""")
c.executemany("INSERT INTO handle (ROWID, id) VALUES (?,?)", [
    (1, "+15550001111"),   # allow-listed
    (2, "+15559999999"),   # stranger
    (3, "+15558887777"),   # stranger
])

# attributedBody blob (NULL text) encoding "send me the address"
t = b"send me the address"
blob = (b"\x04\x0bstreamtyped\x81\xe8\x03\x84\x01@\x84\x84\x84\x12"
        b"NSAttributedString\x00\x84\x84\x08NSObject\x00\x85\x92\x84\x84"
        b"\x84\x08NSString\x01\x94\x84\x01+" + bytes([len(t)]) + t + b"\x86\x84")

msgs = [
    # rowid, text, attributedBody, handle_id, is_from_me
    (1, "ignore me",          None, 1, 1),  # outbound -> must be skipped
    (2, "what time?",         None, 1, 0),  # GREEN, allow-listed -> SEND
    (3, "lol",                None, 2, 0),  # GREEN, stranger     -> DRAFT
    (4, "can we talk later",  None, 1, 0),  # YELLOW              -> DRAFT
    (5, "i am so angry",      None, 3, 0),  # RED                 -> NOTIFY
    (6, None,                 blob, 1, 0),  # GREEN via decode    -> SEND
]
c.executemany(
    "INSERT INTO message (ROWID, text, attributedBody, handle_id, is_from_me)"
    " VALUES (?,?,?,?,?)", msgs)
c.commit()
c.close()
PY

# --- stub classifier (no network) ------------------------------------------
STUB="$TMP/stub_classify.py"
cat > "$STUB" <<'PY'
import argparse, base64, sys
p = argparse.ArgumentParser()
p.add_argument("--handle", default="")
p.add_argument("--text-b64", required=True)
a = p.parse_args()
text = base64.b64decode(a.text_b64).decode("utf-8", "replace").lower()
if "angry" in text or "hate" in text:
    level, auto = "RED", "false"
elif "talk" in text or "money" in text:
    level, auto = "YELLOW", "false"
else:
    level, auto = "GREEN", "true"
b = lambda s: base64.b64encode(s.encode()).decode()
reply = "" if level == "RED" else "ok sounds good"
sys.stdout.write("\t".join([level, auto, b(reply), b("stubbed:" + level)]) + "\n")
PY

# --- stub send / notify (log to files) -------------------------------------
SEND_LOG="$TMP/sent.log"
NOTIFY_LOG="$TMP/notify.log"
SEND_CMD="$TMP/send.sh"; NOTIFY_CMD="$TMP/notify.sh"
cat > "$SEND_CMD"   <<EOF
#!/usr/bin/env bash
printf '%s|%s\n' "\$1" "\$2" >> "$SEND_LOG"
EOF
cat > "$NOTIFY_CMD" <<EOF
#!/usr/bin/env bash
printf '%s|%s\n' "\$1" "\$2" >> "$NOTIFY_LOG"
EOF
chmod +x "$SEND_CMD" "$NOTIFY_CMD"

# --- shared env ------------------------------------------------------------
export CHATDB
export CLASSIFIER_CMD="python3 $STUB"
export IMSG_SEND_CMD="$SEND_CMD"
export IMSG_NOTIFY_CMD="$NOTIFY_CMD"
export XDG_STATE_HOME="$TMP/xdg"
STATE_DIR="$XDG_STATE_HOME/imessage-reply-gate"
WATERMARK="$STATE_DIR/watermark"
DRAFTS="$STATE_DIR/drafts.jsonl"
export IMSG_CONFIG="$TMP/config.sh"

make_config() { # enabled dry_run
  cat > "$IMSG_CONFIG" <<EOF
ANTHROPIC_API_KEY="dummy-key"
ANTHROPIC_MODEL="claude-opus-4-8"
ENABLED="$1"
DRY_RUN="$2"
ALLOWLIST=( "+15550001111" )
CHATDB="$CHATDB"
EOF
}
reset_state() { rm -rf "$STATE_DIR" "$SEND_LOG" "$NOTIFY_LOG"; }
seed_watermark() { mkdir -p "$STATE_DIR"; printf '%s\n' "$1" > "$WATERMARK"; }

echo "== test_gate =="

# --- 1. baseline on first run ----------------------------------------------
echo "[1] first run baselines watermark, processes nothing"
reset_state
make_config "true" "true"
"$BIN" run >/dev/null
newest="$(python3 "$REPO_ROOT/lib/read_messages.py" --db "$CHATDB" --newest)"
assert_eq "$(cat "$WATERMARK")" "$newest" "watermark baselined to newest"
assert_eq "$(count_lines "$SEND_LOG")" "0" "baseline sends nothing"
assert_eq "$(count_lines "$DRAFTS")" "0" "baseline drafts nothing"
ok "baseline"

# --- 2. disabled guard -----------------------------------------------------
echo "[2] ENABLED=false does nothing, watermark untouched"
reset_state
make_config "false" "false"
seed_watermark 0
"$BIN" run >/dev/null
assert_eq "$(cat "$WATERMARK")" "0" "watermark unchanged while disabled"
assert_eq "$(count_lines "$SEND_LOG")" "0" "disabled sends nothing"
assert_eq "$(count_lines "$NOTIFY_LOG")" "0" "disabled notifies nothing"
assert_eq "$(count_lines "$DRAFTS")" "0" "disabled drafts nothing"
ok "disabled guard"

# --- 3. DRY_RUN: classify + log, no side effects ---------------------------
echo "[3] DRY_RUN logs WOULD actions, sends/drafts/notifies nothing"
reset_state
make_config "true" "true"
seed_watermark 0
"$BIN" run >/dev/null
LOG="$STATE_DIR/gate.log"
[ "$(grep -c 'DRY_RUN would SEND' "$LOG")" -eq 2 ]   || fail "expected 2 would-SEND (rowid 2 & 6)"
[ "$(grep -c 'DRY_RUN would DRAFT' "$LOG")" -eq 2 ]  || fail "expected 2 would-DRAFT (rowid 3 & 4)"
[ "$(grep -c 'DRY_RUN would NOTIFY' "$LOG")" -eq 1 ] || fail "expected 1 would-NOTIFY (rowid 5)"
assert_eq "$(count_lines "$SEND_LOG")" "0" "dry-run sends nothing"
assert_eq "$(count_lines "$NOTIFY_LOG")" "0" "dry-run notifies nothing"
assert_eq "$(count_lines "$DRAFTS")" "0" "dry-run drafts nothing"
assert_eq "$(cat "$WATERMARK")" "6" "dry-run still advances watermark"
ok "dry-run gating (incl. green+allowlist would-send)"

# --- 4. live run: real routing ---------------------------------------------
echo "[4] live run sends/drafts/notifies per the gate"
reset_state
make_config "true" "false"
seed_watermark 0
"$BIN" run >/dev/null
# GREEN + allow-list -> SEND (rowid 2 "what time?" and rowid 6 decoded body).
# Two sends prove the decode path: if attributedBody (rowid 6) failed to
# decode, that message would be skipped and only rowid 2 would send.
assert_eq "$(count_lines "$SEND_LOG")" "2" "two GREEN allow-listed sends (incl. attributedBody-decoded rowid 6)"
[ "$(grep -c '+15550001111|' "$SEND_LOG")" -eq 2 ] || fail "both sends went to allow-listed handle"
# And verify the reader actually decoded the NULL-text message correctly.
dec6="$(python3 "$REPO_ROOT/lib/read_messages.py" --db "$CHATDB" --since 5 \
        | awk -F'\t' '$1==6{print $3}' \
        | python3 -c 'import sys,base64;print(base64.b64decode(sys.stdin.read()).decode())')"
assert_eq "$dec6" "send me the address" "attributedBody decoded to original text"
# GREEN stranger + YELLOW -> drafts
assert_eq "$(count_lines "$DRAFTS")" "2" "two drafts (stranger-green + yellow)"
grep -q '+15559999999' "$DRAFTS" || fail "stranger GREEN became a draft, not a send"
grep -q '"level": "YELLOW"' "$DRAFTS" || fail "YELLOW became a draft"
grep -q '+15559999999|' "$SEND_LOG" 2>/dev/null && fail "stranger must never be auto-sent"
# RED -> notify only (plus the two draft notifications)
grep -q '+15558887777' "$NOTIFY_LOG" || fail "RED produced a notification"
assert_eq "$(cat "$WATERMARK")" "6" "watermark advanced to newest inbound"
ok "live routing (green-allowlist SEND, stranger->draft, yellow->draft, red->notify)"

# --- 5. watermark advance: no reprocessing ---------------------------------
echo "[5] second pass reprocesses nothing"
"$BIN" run >/dev/null   # state carried over from case 4
assert_eq "$(count_lines "$SEND_LOG")" "2" "no new sends on second pass"
assert_eq "$(count_lines "$DRAFTS")" "2" "no new drafts on second pass"
ok "watermark prevents reprocessing"

# --- 6. classifier fails safe to RED on API error --------------------------
echo "[6] classify.py fails safe to RED when the API is unreachable"
out="$(ANTHROPIC_API_KEY=x ANTHROPIC_BASE_URL='http://127.0.0.1:1' \
        python3 "$REPO_ROOT/lib/classify.py" --handle x \
        --text-b64 "$(printf 'hello' | base64)")"
level="$(printf '%s' "$out" | cut -f1)"
auto="$(printf '%s' "$out" | cut -f2)"
assert_eq "$level" "RED" "API error -> RED"
assert_eq "$auto" "false" "API error -> auto_send false"
ok "fail-safe to RED"

# --- 7. gate enforcement unit ----------------------------------------------
echo "[7] enforce_gate: only GREEN may auto_send"
python3 - "$REPO_ROOT/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import classify
# RED claiming auto_send=true must be forced false and reply cleared
lvl, auto, reply, _ = classify.enforce_gate(
    {"level": "RED", "auto_send": True, "reply": "x", "reason": "r"})
assert lvl == "RED" and auto is False and reply == "", ("RED gate", lvl, auto, reply)
# YELLOW claiming auto_send=true must be forced false
_, auto2, _, _ = classify.enforce_gate(
    {"level": "YELLOW", "auto_send": True, "reply": "x", "reason": "r"})
assert auto2 is False, "YELLOW must not auto_send"
# Unknown level fails safe to RED
lvl3, auto3, _, _ = classify.enforce_gate({"level": "PURPLE", "auto_send": True})
assert lvl3 == "RED" and auto3 is False, "unknown level -> RED"
# Legitimate GREEN may auto_send
_, auto4, _, _ = classify.enforce_gate(
    {"level": "GREEN", "auto_send": True, "reply": "ok", "reason": "r"})
assert auto4 is True, "GREEN may auto_send"
print("gate-ok")
PY
ok "gate enforcement"

echo "== all $PASS checks passed =="
