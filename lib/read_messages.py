#!/usr/bin/env python3
"""Read-only reader for the macOS Messages database (~/Library/Messages/chat.db).

Design goals:
  * NEVER write to or lock the real database. We open it with SQLite's
    immutable read-only URI so a live Messages app cannot be disturbed.
  * Handle the common case where message.text is NULL and the actual body is
    stored in message.attributedBody (an NSAttributedString "streamtyped" blob).
  * Emit a watermark-friendly, shell-parseable stream.

Subcommands:
  --newest                 Print the newest message ROWID (for first-run baselining).
  --since ROWID            Print every *inbound* message with ROWID > ROWID as
                           TSV lines: "<rowid>\t<base64(handle)>\t<base64(text)>".
                           BOTH the handle and the body are base64-encoded so a
                           handle or message containing a tab/newline can never
                           inject a field or forge an extra stream line. rowid is
                           a SQLite INTEGER and is always tab/newline-free.

Only stdlib is used.
"""

import argparse
import base64
import os
import sqlite3
import sys

DEFAULT_DB = os.path.expanduser("~/Library/Messages/chat.db")


def open_db(path):
    """Open chat.db strictly read-only and immutable (no locks, no writes)."""
    if not os.path.exists(path):
        sys.stderr.write(f"read_messages: database not found: {path}\n")
        sys.exit(2)
    uri = f"file:{path}?mode=ro&immutable=1"
    return sqlite3.connect(uri, uri=True)


def decode_attributed_body(blob):
    """Best-effort extraction of text from an attributedBody streamtyped blob.

    The macOS "streamtyped" archive embeds the message text shortly after an
    "NSString" class marker, introduced by a '+' (0x2b) byte and a length
    prefix. This heuristic matches the layout produced by Messages and is the
    approach used by most chat.db readers. Returns None if it can't decode.
    """
    if not blob:
        return None
    if isinstance(blob, str):
        blob = blob.encode("utf-8", "replace")
    marker = b"NSString"
    idx = blob.find(marker)
    if idx == -1:
        return None
    rest = blob[idx + len(marker):]
    plus = rest.find(b"+")
    if plus == -1:
        return None
    rest = rest[plus + 1:]
    if not rest:
        return None
    length = rest[0]
    start = 1
    # Long strings use 0x81/0x82 escape prefixes for multi-byte lengths.
    if length == 0x81:
        length = int.from_bytes(rest[1:3], "little")
        start = 3
    elif length == 0x82:
        length = int.from_bytes(rest[1:4], "little")
        start = 4
    text_bytes = rest[start:start + length]
    if not text_bytes:
        return None
    return text_bytes.decode("utf-8", "replace")


def message_text(text, attributed_body):
    """Return the message body, preferring the plain text column."""
    if text:
        return text
    decoded = decode_attributed_body(attributed_body)
    return decoded or ""


def cmd_newest(conn):
    cur = conn.execute("SELECT MAX(ROWID) FROM message")
    row = cur.fetchone()
    print(row[0] if row and row[0] is not None else 0)


def cmd_since(conn, watermark):
    # is_from_me = 0  -> inbound only. We never react to our own messages.
    cur = conn.execute(
        """
        SELECT m.ROWID, COALESCE(h.id, ''), m.text, m.attributedBody
        FROM message m
        LEFT JOIN handle h ON m.handle_id = h.ROWID
        WHERE m.ROWID > ? AND m.is_from_me = 0
        ORDER BY m.ROWID ASC
        """,
        (watermark,),
    )
    out = sys.stdout
    for rowid, handle, text, attributed_body in cur:
        body = message_text(text, attributed_body)
        if not body.strip():
            # Skip non-text events (reactions, attachments-only, group joins).
            continue
        # Encode BOTH fields. A handle (or a group/NULL handle -> '') containing
        # a tab/newline must not be able to slide into another field or forge a
        # phantom row downstream; base64 has no tab/newline in its alphabet.
        b64handle = base64.b64encode((handle or "").encode("utf-8")).decode("ascii")
        b64body = base64.b64encode(body.encode("utf-8")).decode("ascii")
        out.write(f"{rowid}\t{b64handle}\t{b64body}\n")


def main(argv=None):
    parser = argparse.ArgumentParser(description="Read-only chat.db reader")
    parser.add_argument("--db", default=os.environ.get("CHATDB", DEFAULT_DB))
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--newest", action="store_true",
                       help="print newest ROWID (for baselining)")
    group.add_argument("--since", type=int, metavar="ROWID",
                       help="print inbound messages with ROWID > value")
    args = parser.parse_args(argv)

    conn = open_db(args.db)
    try:
        if args.newest:
            cmd_newest(conn)
        else:
            cmd_since(conn, args.since)
    finally:
        conn.close()


if __name__ == "__main__":
    main()
