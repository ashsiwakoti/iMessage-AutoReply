# shellcheck shell=bash
# ---------------------------------------------------------------------------
# imessage-reply-gate configuration TEMPLATE.
#
#   1. Copy this file to config/config.sh   (config.sh is gitignored)
#   2. Fill in your real values below.
#   3. NEVER commit config/config.sh — it holds your API key.
#
# This file is sourced by bin/imessage-reply-gate, so it is plain bash.
# ---------------------------------------------------------------------------

# --- Anthropic API ---------------------------------------------------------
# Your Anthropic API key. Get one at https://console.anthropic.com/.
ANTHROPIC_API_KEY="sk-ant-REPLACE-ME"

# Model used for BOTH classification and reply drafting. Opus 4.8 is chosen
# deliberately for the best, most natural replies — do not downgrade for cost.
ANTHROPIC_MODEL="claude-opus-4-8"

# --- Master switches (BOTH default OFF) ------------------------------------
# ENABLED: the tool does nothing at all unless this is exactly "true".
ENABLED="false"

# DRY_RUN: when "true", classify and log what WOULD happen, but never send,
# draft, or notify. STRONGLY RECOMMENDED: keep this "true" for the first days
# so you can read the log and trust the GREEN/YELLOW/RED calls before going
# live. Set to "false" only once you trust it.
DRY_RUN="true"

# --- Allow-list ------------------------------------------------------------
# ONLY these handles can ever receive an automatic GREEN reply. Everyone else
# (and every unknown sender) is drafted-for-review or notify-only.
# An EMPTY list means nobody is auto-replied to — everything becomes a draft.
# Use the exact handle as it appears in Messages: a phone number in E.164
# form (+15551234567) or an iMessage email address.
ALLOWLIST=(
  # "+15551234567"
  # "friend@icloud.com"
)

# --- Optional --------------------------------------------------------------
# Seconds between passes in `watch` mode. (A non-numeric value falls back to 15.)
WATCH_INTERVAL="15"

# Max messages classified per pass — a cost ceiling so a group blast or a
# history replay can't run up an unbounded API bill. The remainder is handled
# on the next pass (the watermark only advances over rows actually processed).
# A non-numeric/zero value falls back to 50.
MAX_PER_PASS="50"

# Path to the Messages database. The default is correct for standard macOS.
# CHATDB="$HOME/Library/Messages/chat.db"

# Advanced: override the API base URL (e.g. a proxy). Normally leave unset.
# ANTHROPIC_BASE_URL="https://api.anthropic.com"
