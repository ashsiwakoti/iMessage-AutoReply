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
# GREEN whose reply leaks sensitive content must be DOWNGRADED (no auto_send)
for bad in ("my address is 742 Evergreen Terrace",
            "venmo me $20", "call me at 555-123-4567",
            "see http://example.com", "email me at a@b.com"):
    _, autob, _, _ = classify.enforce_gate(
        {"level": "GREEN", "auto_send": True, "reply": bad, "reason": "r"})
    assert autob is False, ("sensitive GREEN reply must not auto_send", bad)
# A plainly-safe GREEN reply still auto-sends
_, autoc, _, _ = classify.enforce_gate(
    {"level": "GREEN", "auto_send": True, "reply": "omw see you soon", "reason": "r"})
assert autoc is True, "safe GREEN reply still auto-sends"
print("gate-ok")
PY
ok "gate enforcement (incl. sensitive-reply downgrade)"

# --- 8. DRY_RUN fails SAFE on non-canonical values -------------------------
echo "[8] DRY_RUN that isn't exactly 'false' never sends (fail-safe)"
# 8a: a typo'd value ("1") must behave as dry-run, not live.
reset_state
make_config "true" "1"
seed_watermark 0
"$BIN" run >/dev/null
assert_eq "$(count_lines "$SEND_LOG")" "0" "DRY_RUN=1 sends nothing"
assert_eq "$(count_lines "$DRAFTS")" "0" "DRY_RUN=1 drafts nothing"
[ "$(grep -c 'DRY_RUN would' "$STATE_DIR/gate.log")" -ge 1 ] || fail "DRY_RUN=1 should still classify+log"
# 8b: DRY_RUN omitted entirely must default to dry-run, not live.
reset_state
cat > "$IMSG_CONFIG" <<EOF
ANTHROPIC_API_KEY="dummy-key"
ENABLED="true"
ALLOWLIST=( "+15550001111" )
CHATDB="$CHATDB"
EOF
seed_watermark 0
"$BIN" run >/dev/null
assert_eq "$(count_lines "$SEND_LOG")" "0" "missing DRY_RUN defaults to dry-run (no sends)"
ok "DRY_RUN fail-safe"

# --- 9. allow-list normalization -------------------------------------------
echo "[9] allow-list matches across phone formatting / email case, but not loosely"
NORMDB="$TMP/norm.db"
python3 - "$NORMDB" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.executescript("""
CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
CREATE TABLE message (ROWID INTEGER PRIMARY KEY, text TEXT, attributedBody BLOB,
  handle_id INTEGER, is_from_me INTEGER, date INTEGER);
""")
c.executemany("INSERT INTO handle (ROWID, id) VALUES (?,?)", [
    (1, "+15550001111"),        # matches a messily-formatted allow-list entry
    (2, "friend@icloud.com"),   # matches a differently-cased email entry
    (3, "5550002222"),          # no country code -> must NOT match "+1555..."
])
c.executemany("INSERT INTO message (ROWID,text,attributedBody,handle_id,is_from_me)"
              " VALUES (?,?,?,?,?)", [
    (1, "hi", None, 1, 0),
    (2, "hi", None, 2, 0),
    (3, "hi", None, 3, 0),
])
c.commit(); c.close()
PY
reset_state
cat > "$IMSG_CONFIG" <<EOF
ANTHROPIC_API_KEY="dummy-key"
ENABLED="true"
DRY_RUN="false"
ALLOWLIST=( "+1 (555) 000-1111" "Friend@iCloud.COM" "+1-555-000-3333" )
CHATDB="$NORMDB"
EOF
seed_watermark 0
CHATDB="$NORMDB" "$BIN" run >/dev/null
assert_eq "$(count_lines "$SEND_LOG")" "2" "formatted phone + cased email both auto-sent"
grep -q '+15550001111|' "$SEND_LOG" || fail "messily-formatted phone entry matched"
grep -q 'friend@icloud.com|' "$SEND_LOG" || fail "differently-cased email entry matched"
grep -q '5550002222|' "$SEND_LOG" && fail "no-country-code number must NOT match +1 entry"
grep -q '5550002222' "$DRAFTS" || fail "no-country-code GREEN should fall through to a draft"
ok "allow-list normalization (and conservative non-match)"

# --- 10. classifier default works from a path containing spaces ------------
echo "[10] default classifier invocation survives a repo path with spaces"
SPACED="$TMP/has space/repo"
mkdir -p "$SPACED/bin" "$SPACED/lib"
cp "$BIN" "$SPACED/bin/imessage-reply-gate"
cp "$REPO_ROOT/lib/read_messages.py" "$SPACED/lib/read_messages.py"
# A network-free stub installed AS lib/classify.py, so the default code path
# (python3 "$LIB_DIR/classify.py") is what runs. If the spaced path were
# word-split, python3 would fail to find it and nothing would send.
cat > "$SPACED/lib/classify.py" <<'PY'
import argparse, base64, sys
p = argparse.ArgumentParser(); p.add_argument("--handle", default=""); p.add_argument("--text-b64", required=True)
a = p.parse_args()
b = lambda s: base64.b64encode(s.encode()).decode()
sys.stdout.write("\t".join(["GREEN", "true", b("ok"), b("spaced")]) + "\n")
PY
reset_state
make_config "true" "false"   # ALLOWLIST=( "+15550001111" ), CHATDB=$CHATDB
seed_watermark 0
( unset CLASSIFIER_CMD; CHATDB="$CHATDB" "$SPACED/bin/imessage-reply-gate" run >/dev/null )
[ "$(count_lines "$SEND_LOG")" -ge 1 ] || fail "default classifier never ran from a spaced path"
grep -q '+15550001111|' "$SEND_LOG" || fail "spaced-path classifier produced the expected send"
ok "spaced-path default classifier"

# --- 11. content is passed as data, never shell/AppleScript-evaluated ------
echo "[11] injection-laden reply/reason are passed verbatim, not executed"
PWNED="$TMP/pwned"
INJ="$TMP/inj_classify.py"
cat > "$INJ" <<'PY'
import argparse, base64, os, sys
p = argparse.ArgumentParser(); p.add_argument("--handle", default=""); p.add_argument("--text-b64", required=True)
a = p.parse_args()
text = base64.b64decode(a.text_b64).decode("utf-8", "replace").lower()
b = lambda s: base64.b64encode(s.encode()).decode()
evil = 'evil"; $(touch ' + os.environ["PWNED"] + ') `id` \\done'
if "angry" in text:                       # RED -> NOTIFY carries evil reason
    sys.stdout.write("\t".join(["RED", "false", b(""), b(evil)]) + "\n")
else:                                      # GREEN -> SEND carries evil reply
    sys.stdout.write("\t".join(["GREEN", "true", b(evil), b(evil)]) + "\n")
PY
reset_state
make_config "true" "false"
seed_watermark 0
PWNED="$PWNED" CLASSIFIER_CMD="python3 $INJ" "$BIN" run >/dev/null
[ -e "$PWNED" ] && fail "command substitution in model content was EXECUTED"
grep -Fq 'evil"; $(touch' "$SEND_LOG" || fail "reply not passed verbatim to send"
grep -Fq '$(touch' "$NOTIFY_LOG" || fail "reason not passed verbatim to notify"
ok "no injection from model-supplied content"

# --- 12. corrupt watermark fails closed (no history replay) -----------------
echo "[12] a non-numeric watermark refuses to process and is left intact"
reset_state
make_config "true" "false"
seed_watermark "garbage"
"$BIN" run >/dev/null || true   # cmd_run returns nonzero by design here
assert_eq "$(count_lines "$SEND_LOG")" "0" "corrupt watermark sends nothing"
assert_eq "$(cat "$WATERMARK")" "garbage" "corrupt watermark left untouched for repair"
grep -q 'not a number' "$STATE_DIR/gate.log" || fail "should log the corruption"
ok "watermark integrity guard"

# --- 13. empty reply field must not slide the reason into the reply slot -----
echo "[13] a GREEN with an empty reply never auto-sends the reason text"
EMPTYSTUB="$TMP/empty_classify.py"
cat > "$EMPTYSTUB" <<'PY'
import argparse, base64, sys
p = argparse.ArgumentParser(); p.add_argument("--handle", default=""); p.add_argument("--text-b64", required=True)
p.parse_args()
b = lambda s: base64.b64encode(s.encode()).decode()
# GREEN + auto but an EMPTY reply, with a distinctive reason. base64("") is the
# empty string, so this exercises the empty-TSV-field path.
sys.stdout.write("\t".join(["GREEN", "true", b(""), b("REASONLEAKTOKEN")]) + "\n")
PY
reset_state
make_config "true" "false"
seed_watermark 1
CLASSIFIER_CMD="python3 $EMPTYSTUB" "$BIN" run >/dev/null
grep -Fq 'REASONLEAKTOKEN' "$SEND_LOG" && fail "reason text leaked into the sent reply"
ok "empty reply field parsed safely"

# --- 14. orchestrator backstop: sensitive GREEN reply -> draft, not send ----
echo "[14] a GREEN auto reply that leaks an address is drafted, never sent"
ADDRSTUB="$TMP/addr_classify.py"
cat > "$ADDRSTUB" <<'PY'
import argparse, base64, sys
p = argparse.ArgumentParser(); p.add_argument("--handle", default=""); p.add_argument("--text-b64", required=True)
p.parse_args()
b = lambda s: base64.b64encode(s.encode()).decode()
# GREEN + auto, but the reply leaks a street address. The orchestrator's
# independent guard (reply_is_sensitive) must downgrade this to a draft even
# though the stub never calls classify.enforce_gate.
sys.stdout.write("\t".join(["GREEN", "true", b("sure, come to 742 Evergreen Terrace"), b("addr")]) + "\n")
PY
reset_state
make_config "true" "false"           # ALLOWLIST=( "+15550001111" )
seed_watermark 1                      # process rowid 2 (allow-listed) onward
CLASSIFIER_CMD="python3 $ADDRSTUB" "$BIN" run >/dev/null
assert_eq "$(count_lines "$SEND_LOG")" "0" "address-leaking GREEN is never auto-sent"
grep -q '+15550001111' "$DRAFTS" || fail "address-leaking GREEN to allow-listed handle became a draft"
grep -q '742 Evergreen Terrace' "$DRAFTS" || fail "the drafted reply text is preserved for review"
ok "sensitive-reply backstop (orchestrator)"

# --- 15. single-instance lock prevents concurrent duplicate processing ------
echo "[15] a held lock makes a concurrent run a no-op (no double-send)"
reset_state
make_config "true" "false"
seed_watermark 1
mkdir -p "$STATE_DIR/.lock"
printf '%s\n' "$$" > "$STATE_DIR/.lock/pid"   # this test process is alive => lock held
"$BIN" run >/dev/null
assert_eq "$(count_lines "$SEND_LOG")" "0" "locked run sends nothing"
assert_eq "$(cat "$WATERMARK")" "1" "locked run does not advance the watermark"
grep -q 'another instance holds the lock' "$STATE_DIR/gate.log" || fail "should log the lock contention"
rm -rf "$STATE_DIR/.lock"
ok "single-instance lock"

# --- 16. empty/truncated watermark fails closed (no history replay) ---------
echo "[16] an empty (0-byte) watermark fails closed instead of replaying history"
reset_state
make_config "true" "false"
mkdir -p "$STATE_DIR"
: > "$WATERMARK"                      # exactly what a partial write after a crash leaves
"$BIN" run >/dev/null || true        # returns nonzero by design
assert_eq "$(count_lines "$SEND_LOG")" "0" "empty watermark sends nothing"
[ -s "$WATERMARK" ] && fail "empty watermark must be left untouched for repair" || true
grep -q 'watermark is empty or not a number' "$STATE_DIR/gate.log" || fail "should log the empty-watermark refusal"
ok "empty watermark fail-closed"

# --- 17. first run with an unreadable chat.db does NOT baseline to 0 ---------
echo "[17] first run with an unreadable chat.db refuses (no baseline-to-0 replay seed)"
reset_state
cat > "$IMSG_CONFIG" <<EOF
ANTHROPIC_API_KEY="dummy-key"
ENABLED="true"
DRY_RUN="false"
ALLOWLIST=( "+15550001111" )
CHATDB="$TMP/does-not-exist.db"
EOF
"$BIN" run >/dev/null || true
[ -f "$WATERMARK" ] && fail "must NOT create a watermark when chat.db can't be read" || true
assert_eq "$(count_lines "$SEND_LOG")" "0" "unreadable db sends nothing"
grep -q 'could not read chat.db to baseline' "$STATE_DIR/gate.log" || fail "should log the read failure"
ok "no baseline-to-0 on unreadable db"

# --- 18. group / NULL-handle message: real text reaches the gate, never sent -
echo "[18] a NULL-handle (group) message reaches the classifier with real text, never auto-sends"
NULLDB="$TMP/nullh.db"
python3 - "$NULLDB" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.executescript("""
CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
CREATE TABLE message (ROWID INTEGER PRIMARY KEY, text TEXT, attributedBody BLOB,
  handle_id INTEGER, is_from_me INTEGER, date INTEGER);
""")
# handle_id points to a nonexistent handle row => COALESCE(h.id,'') => ''
c.execute("INSERT INTO message (ROWID,text,attributedBody,handle_id,is_from_me)"
          " VALUES (?,?,?,?,?)", (2, "what time?", None, 99, 0))
c.commit(); c.close()
PY
ECHOSTUB="$TMP/echo_classify.py"
cat > "$ECHOSTUB" <<'PY'
import argparse, base64, sys
p = argparse.ArgumentParser(); p.add_argument("--handle", default=""); p.add_argument("--text-b64", required=True)
a = p.parse_args()
text = base64.b64decode(a.text_b64).decode("utf-8", "replace")
b = lambda s: base64.b64encode(s.encode()).decode()
# YELLOW so it always drafts; echo what we received so the test can verify it.
sys.stdout.write("\t".join(["YELLOW", "false", b("draft"),
                            b("GOTTEXT[" + text + "]HANDLE[" + a.handle + "]")]) + "\n")
PY
reset_state
cat > "$IMSG_CONFIG" <<EOF
ANTHROPIC_API_KEY="dummy-key"
ENABLED="true"
DRY_RUN="false"
ALLOWLIST=( "+15550001111" )
CHATDB="$NULLDB"
EOF
seed_watermark 1
CLASSIFIER_CMD="python3 $ECHOSTUB" CHATDB="$NULLDB" "$BIN" run >/dev/null
assert_eq "$(count_lines "$SEND_LOG")" "0" "null-handle message is never auto-sent"
grep -Fq 'GOTTEXT[what time?]' "$DRAFTS" || fail "classifier must receive the REAL text, not an empty/shifted field"
grep -Fq 'HANDLE[]' "$DRAFTS" || fail "a NULL handle must arrive empty, not as base64 garbage"
ok "group/null-handle parsed without field-slide"

# --- 19. state dir and files are owner-only (no PII leak to other users) -----
echo "[19] state dir is 0700 and drafts/log are 0600"
reset_state
make_config "true" "false"
seed_watermark 1
"$BIN" run >/dev/null
perm() { python3 -c 'import os,sys;print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$1"; }
assert_eq "$(perm "$STATE_DIR")" "700" "state dir is 0700"
assert_eq "$(perm "$DRAFTS")" "600" "drafts.jsonl is 0600"
assert_eq "$(perm "$STATE_DIR/gate.log")" "600" "gate.log is 0600"
ok "state files are owner-only"

# --- 20. launchd logs live outside the repo and are gitignored --------------
echo "[20] launchd template logs are out-of-repo and gitignored"
PLIST="$REPO_ROOT/launchd/com.example.imessage-reply-gate.plist.template"
grep -q '__REPO_ROOT__/launchd-stdout.log' "$PLIST" && fail "launchd stdout log must not be inside the repo" || true
grep -q '__REPO_ROOT__/launchd-stderr.log' "$PLIST" && fail "launchd stderr log must not be inside the repo" || true
grep -Eq 'launchd-.*\.log' "$REPO_ROOT/.gitignore" || fail "launchd-*.log must be gitignored as a backstop"
ok "launchd logs out-of-repo + gitignored"

# --- 21. watermark above newest ROWID (db restored) re-baselines ------------
echo "[21] a watermark above the newest ROWID re-baselines instead of silently skipping"
reset_state
make_config "true" "false"           # CHATDB's newest inbound ROWID is 6
seed_watermark 9999
"$BIN" run >/dev/null
grep -q 'chat.db reset/restored' "$STATE_DIR/gate.log" || fail "should warn that watermark > newest"
assert_eq "$(cat "$WATERMARK")" "6" "watermark re-baselined to the newest ROWID"
assert_eq "$(count_lines "$SEND_LOG")" "0" "re-baseline does not replay/auto-send history"
ok "rowid-reset detection"

# --- 22. MAX_PER_PASS bounds messages processed per pass --------------------
echo "[22] MAX_PER_PASS caps how many messages a single pass classifies"
reset_state
cat > "$IMSG_CONFIG" <<EOF
ANTHROPIC_API_KEY="dummy-key"
ENABLED="true"
DRY_RUN="true"
MAX_PER_PASS="2"
ALLOWLIST=( "+15550001111" )
CHATDB="$CHATDB"
EOF
seed_watermark 1                      # inbound rows 2,3,4,5,6 = 5 messages
"$BIN" run >/dev/null
LOG="$STATE_DIR/gate.log"
assert_eq "$(grep -c 'DRY_RUN would' "$LOG")" "2" "only MAX_PER_PASS=2 messages processed this pass"
grep -q 'reached MAX_PER_PASS' "$LOG" || fail "should log when the cap is hit"
assert_eq "$(cat "$WATERMARK")" "3" "watermark advances only over the 2 processed rows"
"$BIN" run >/dev/null                 # next pass picks up the next batch
assert_eq "$(grep -c 'DRY_RUN would' "$LOG")" "4" "second pass processes the next 2"
ok "per-pass cost cap"

# --- 23. enforce_gate requires a REAL boolean auto_send ---------------------
echo "[23] enforce_gate: a non-boolean auto_send never enables auto-send"
python3 - "$REPO_ROOT/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import classify
# string "false" must NOT be truthy-true (bool("false") is True — the trap)
_, a1, _, _ = classify.enforce_gate({"level":"GREEN","auto_send":"false","reply":"ok","reason":"r"})
assert a1 is False, ("string 'false' must not auto_send", a1)
# any non-bool (int, "true" string) must NOT enable auto_send
_, a2, _, _ = classify.enforce_gate({"level":"GREEN","auto_send":1,"reply":"ok","reason":"r"})
assert a2 is False, ("int 1 must not auto_send", a2)
_, a3, _, _ = classify.enforce_gate({"level":"GREEN","auto_send":"true","reply":"ok","reason":"r"})
assert a3 is False, ("string 'true' must not auto_send", a3)
# a genuine boolean true still works
_, a4, _, _ = classify.enforce_gate({"level":"GREEN","auto_send":True,"reply":"ok","reason":"r"})
assert a4 is True, ("real bool True must auto_send", a4)
# scheme-less link in a GREEN reply is still downgraded
_, a5, _, _ = classify.enforce_gate({"level":"GREEN","auto_send":True,"reply":"meet at example.com","reason":"r"})
assert a5 is False, ("scheme-less link must downgrade", a5)
print("bool-ok")
PY
ok "strict boolean auto_send (+ scheme-less link downgrade)"

# --- 24. an invalid WATCH_INTERVAL never kills the watch loop ---------------
echo "[24] a non-numeric WATCH_INTERVAL is normalized to 15 (watcher survives)"
reset_state
cat > "$IMSG_CONFIG" <<EOF
ANTHROPIC_API_KEY="dummy-key"
ENABLED="true"
DRY_RUN="true"
WATCH_INTERVAL="not-a-number"
ALLOWLIST=( "+15550001111" )
CHATDB="$CHATDB"
EOF
seed_watermark 6                      # nothing to process; we only check the loop survives
"$BIN" watch >/dev/null 2>&1 &
WPID=$!
sleep 1
kill "$WPID" 2>/dev/null || true
wait "$WPID" 2>/dev/null || true
grep -q 'polling every 15s' "$STATE_DIR/gate.log" || fail "invalid WATCH_INTERVAL should normalize to 15"
ok "watch-interval guard"

echo "== all $PASS checks passed =="
