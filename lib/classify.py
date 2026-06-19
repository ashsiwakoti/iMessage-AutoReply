#!/usr/bin/env python3
"""Opus 4.8 sensitivity classifier + reply drafter — and the SAFETY GATE.

Given one incoming iMessage, ask Claude Opus 4.8 to classify it into
GREEN / YELLOW / RED and (only when safe) draft a reply in the owner's voice.

The model is called with the Python standard library only (urllib) — there is
no SDK to install.

This module is the safety gate:
  * Only GREEN may carry auto_send=true. The gate forces auto_send=false for
    anything that isn't GREEN, regardless of what the model returned.
  * Any unknown/garbled level, any API/network/parse error, and any model
    refusal all FAIL SAFE to RED with auto_send=false and an empty reply.

CLI contract (kept identical for the real classifier and the test stub):
  classify.py --handle <handle> --text-b64 <base64-of-message-text>
Output: a single TSV line on stdout:
  <LEVEL>\t<AUTO_SEND>\t<base64(reply)>\t<base64(reason)>
  where LEVEL in {GREEN,YELLOW,RED}, AUTO_SEND in {true,false}.

Reads ANTHROPIC_API_KEY (required), ANTHROPIC_MODEL (default claude-opus-4-8),
and ANTHROPIC_BASE_URL (default https://api.anthropic.com) from the env.
"""

import argparse
import base64
import json
import os
import re
import sys
import urllib.error
import urllib.request

MODEL = os.environ.get("ANTHROPIC_MODEL", "claude-opus-4-8")
BASE_URL = os.environ.get("ANTHROPIC_BASE_URL", "https://api.anthropic.com")
API_VERSION = "2023-06-01"
TIMEOUT = float(os.environ.get("CLASSIFY_TIMEOUT", "30"))

VALID_LEVELS = ("GREEN", "YELLOW", "RED")

SYSTEM_PROMPT = """\
You triage ONE incoming iMessage on behalf of the phone's owner and, only when
it is clearly safe and trivial, draft a short reply in the owner's voice.

Classify into exactly one sensitivity level:

GREEN  = casual / logistical / simple. Examples: "what time?", "send the
         address", "lol", "omw", "you free later?", confirmations of already-
         settled trivial plans. Nothing personal, emotional, or consequential.
YELLOW = personal, emotional, scheduling-with-stakes, money, school/work, or
         anything that needs the owner's own context or judgment to answer well.
RED    = conflict, romance, sexual, legal, medical, financial, family drama,
         anger, threats, emergencies — or ANYTHING you are unsure about.

Decision rules:
- auto_send may be true ONLY for GREEN. For YELLOW and RED it MUST be false.
- When uncertain, choose the MORE sensitive level (prefer RED over YELLOW over
  GREEN). It is always safer to draft-for-review than to auto-send.
- For GREEN you may set auto_send=true only if a generic, safe, noncommittal
  reply is obviously fine without the owner's input.

Draft the "reply" in the owner's texting style:
- casual, short, often lowercase, no fake enthusiasm, no exclamation pile-ups
- never make promises, commitments, or agree to specific times/plans
- never share addresses, locations, money details, or other personal info
- if the level is RED, leave "reply" empty.

"reason" is one short phrase explaining the classification.
Return only the structured JSON object.
"""

OUTPUT_SCHEMA = {
    "type": "object",
    "properties": {
        "level": {"type": "string", "enum": list(VALID_LEVELS)},
        "auto_send": {"type": "boolean"},
        "reply": {"type": "string"},
        "reason": {"type": "string"},
    },
    "required": ["level", "auto_send", "reply", "reason"],
    "additionalProperties": False,
}


# Deterministic post-filter on the DRAFTED reply. The prompt tells the model
# never to share addresses, contacts, money details, or links, but a prompt is
# not a guarantee. These patterns catch the obvious leaks and DOWNGRADE an
# otherwise-auto-sendable GREEN reply to a draft. They only ever flip
# auto_send true -> false (safe direction), never the reverse.
_SENSITIVE_PATTERNS = (
    ("a link", re.compile(
        r"https?://|www\.|"
        # scheme-less domains: models frequently omit the http:// prefix.
        r"\b[\w-]+\.(?:com|net|org|io|co|me|app|dev|edu|gov|ly|gg|xyz)\b", re.I)),
    ("money/payment info", re.compile(
        r"\$\s?\d|\b(venmo|zelle|cash\s?app|paypal|account\s+number|"
        r"routing\s+number|wire\s+transfer)\b", re.I)),
    ("an email address", re.compile(r"\b[\w.+-]+@[\w-]+\.[\w.-]+\b")),
    ("a street address", re.compile(
        r"\b\d{1,6}\s+\w+(?:\s+\w+){0,4}\s+"
        r"(?:st|street|ave|avenue|rd|road|blvd|boulevard|ln|lane|dr|drive|"
        r"ct|court|way|pl|place|apt|suite|ste|unit|ter|terrace|cir|circle|"
        r"hwy|highway|pkwy|parkway|sq|square|trl|trail|loop|row|crescent)\b",
        re.I)),
    ("a phone number", re.compile(r"\+?\d[\d\-.\s()]{6,}\d")),
)


def sensitive_content(reply):
    """If the reply looks like it leaks something that must not be auto-sent
    without review, return a short label; otherwise None."""
    if not reply:
        return None
    for label, rx in _SENSITIVE_PATTERNS:
        if rx.search(reply):
            return label
    return None


def enforce_gate(parsed):
    """The safety gate. Takes a (possibly untrusted) dict, returns a normalized
    (level, auto_send, reply, reason) tuple that can never auto-send unsafely.
    """
    level = str(parsed.get("level", "")).strip().upper()
    if level not in VALID_LEVELS:
        # Unknown / garbled classification -> fail safe.
        return ("RED", False, "", "unrecognized classification; failed safe to RED")

    reply = parsed.get("reply") or ""
    if not isinstance(reply, str):
        reply = str(reply)
    reason = parsed.get("reason") or ""
    if not isinstance(reason, str):
        reason = str(reason)

    # Require a REAL JSON boolean true. A model that returns auto_send as the
    # string "false" (or any non-empty string, or a number) must never be
    # treated as truthy — bool("false") is True, which would flip in the unsafe
    # direction. `is True` accepts only a genuine boolean true.
    auto = parsed.get("auto_send") is True
    # Defense in depth: ONLY green may auto-send.
    if level != "GREEN":
        auto = False
        if level == "RED":
            reply = ""  # never stage a reply for RED
    elif auto:
        # GREEN + auto: refuse to auto-send a reply that leaks sensitive content.
        leak = sensitive_content(reply)
        if leak:
            auto = False
            reason = "auto-send withheld: reply contains %s; routed to draft" % leak
    return (level, auto, reply, reason)


def call_claude(handle, text):
    """Call Opus 4.8 and return the parsed JSON dict. Raises on any failure."""
    api_key = os.environ.get("ANTHROPIC_API_KEY")
    if not api_key:
        raise RuntimeError("ANTHROPIC_API_KEY is not set")

    sender = handle if handle else "(unknown sender)"
    user_content = (
        f"From: {sender}\n"
        f"Message: {text}\n\n"
        "Classify this message and draft a reply per your instructions."
    )

    body = {
        "model": MODEL,
        "max_tokens": 1024,
        "system": SYSTEM_PROMPT,
        "messages": [{"role": "user", "content": user_content}],
        "output_config": {
            "format": {
                "type": "json_schema",
                "schema": OUTPUT_SCHEMA,
            }
        },
    }
    data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(
        BASE_URL.rstrip("/") + "/v1/messages",
        data=data,
        method="POST",
        headers={
            "content-type": "application/json",
            "x-api-key": api_key,
            "anthropic-version": API_VERSION,
        },
    )
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        payload = json.loads(resp.read().decode("utf-8"))

    # A model refusal must fail safe to RED.
    if payload.get("stop_reason") == "refusal":
        raise RuntimeError("model refused the request")

    text_out = ""
    for block in payload.get("content", []):
        if block.get("type") == "text":
            text_out = block.get("text", "")
            break
    if not text_out:
        raise RuntimeError("no text block in response")

    return json.loads(text_out)


def classify(handle, text):
    """Return a normalized (level, auto, reply, reason). Never raises."""
    try:
        parsed = call_claude(handle, text)
        return enforce_gate(parsed)
    except Exception as exc:  # noqa: BLE401 - fail safe on ANY error
        return ("RED", False, "", f"classifier error, failed safe to RED: {exc}")


def emit(level, auto, reply, reason):
    b64 = lambda s: base64.b64encode(s.encode("utf-8")).decode("ascii")
    sys.stdout.write(
        "\t".join([level, "true" if auto else "false", b64(reply), b64(reason)])
        + "\n"
    )


def main(argv=None):
    parser = argparse.ArgumentParser(description="Opus 4.8 sensitivity gate")
    parser.add_argument("--handle", default="")
    parser.add_argument("--text-b64", required=True)
    args = parser.parse_args(argv)

    try:
        text = base64.b64decode(args.text_b64).decode("utf-8", "replace")
    except Exception:
        # Even a malformed input fails safe rather than crashing the orchestrator.
        emit("RED", False, "", "could not decode message text; failed safe to RED")
        return

    level, auto, reply, reason = classify(args.handle, text)
    emit(level, auto, reply, reason)


if __name__ == "__main__":
    main()
