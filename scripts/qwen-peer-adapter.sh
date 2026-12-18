#!/usr/bin/env bash
# qwen-peer-adapter.sh — Qwen Code CLI adapter for close-protocol verification
# (close_verify_fallback.py --verifier qwen) and peer conversations.
#
# Contract (same exit-code family as the other *-peer-adapter.sh):
#   stdin  — prompt text (text only, no tools)
#   stdout — model answer
#   exit 0 — OK
#   exit 1 — general error (binary missing, args, timeout, empty output, CLI failure)
#   exit 2 — filter violation (caller-side filter, reserved)
#   exit 3 — PII hard block (caller-side filter, reserved)
#
# The caller (close_verify_fallback.py) already passes the projection through
# peer-adapter-filter.py before invoking this adapter. The adapter runs Qwen in
# `--approval-mode plan` (read-only, no edits/shell) and tells the model not to
# use tools. It never writes files into the workspace.
#
# Environment overrides:
#   QWEN_BIN              — path to qwen CLI (default: first `qwen` in PATH)
#   QWEN_MODEL            — optional model id (`-m`), default: CLI settings
#   QWEN_PEER_TIMEOUT_SEC — watchdog deadline in seconds (default: 280)
#
# WSL note: when WSL has no ~/.qwen but Windows has %USERPROFILE%\.qwen, the
# adapter points HOME/USERPROFILE at the Windows profile so Qwen Code finds its
# settings and authentication (checked on WSL + native Windows Qwen Code 0.29.4).

set -uo pipefail

QWEN_BIN="${QWEN_BIN:-$(command -v qwen 2>/dev/null || true)}"
if [ -z "$QWEN_BIN" ] || [ ! -x "$QWEN_BIN" ]; then
  echo "ERROR: qwen binary not found. Install Qwen Code CLI or set QWEN_BIN env var." >&2
  exit 1
fi

if [ "$#" -gt 0 ]; then
  echo "ERROR: unknown argument '$1'; qwen peer adapter takes the prompt on stdin only." >&2
  exit 1
fi

PROMPT=$(cat)
if [ -z "$PROMPT" ]; then
  echo "ERROR: empty prompt from stdin" >&2
  exit 1
fi

# WSL with Windows Qwen Code: reuse the Windows profile if WSL home has no config.
if [ ! -f "$HOME/.qwen/settings.json" ] && command -v cmd.exe >/dev/null 2>&1; then
  _WIN_PROFILE=$(cd /mnt/c 2>/dev/null && cmd.exe /d /c "echo %USERPROFILE%" 2>/dev/null | tr -d '\r' | grep -E '^[A-Za-z]:\\' | tail -1)
  if [ -n "$_WIN_PROFILE" ]; then
    _WSL_PROFILE=$(wslpath -u "$_WIN_PROFILE" 2>/dev/null || true)
    if [ -n "$_WSL_PROFILE" ] && [ -d "$_WSL_PROFILE/.qwen" ]; then
      export HOME="$_WSL_PROFILE"
      export USERPROFILE="$_WIN_PROFILE"
    fi
  fi
fi

QWEN_TIMEOUT="${QWEN_PEER_TIMEOUT_SEC:-280}"
case "$QWEN_TIMEOUT" in
  ''|*[!0-9]*) QWEN_TIMEOUT=280 ;;
esac

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/qwen-peer-XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM
OUT_FILE="$TMP_ROOT/qwen-output.txt"
ERR_FILE="$TMP_ROOT/qwen-error.txt"

QWEN_ARGS=(--approval-mode plan -o text -p "Follow the instructions in the stdin text. Reply with only the requested output. Do not use tools.")
if [ -n "${QWEN_MODEL:-}" ]; then
  QWEN_ARGS=(-m "$QWEN_MODEL" "${QWEN_ARGS[@]}")
fi

timeout "$QWEN_TIMEOUT" "$QWEN_BIN" "${QWEN_ARGS[@]}" <<< "$PROMPT" > "$OUT_FILE" 2> "$ERR_FILE"
RC=$?

if [ "$RC" -eq 124 ]; then
  echo "ERROR: qwen peer call timed out after ${QWEN_TIMEOUT}s" >&2
  exit 1
fi

if [ "$RC" -ne 0 ]; then
  if grep -qiE 'No auth type is selected|not logged in|login required|unauthorized' "$ERR_FILE" 2>/dev/null; then
    echo "ERROR: qwen authentication missing (exit $RC)" >&2
  else
    echo "ERROR: qwen peer call failed with exit code $RC" >&2
  fi
  tail -20 "$ERR_FILE" >&2 2>/dev/null || true
  exit 1
fi

if [ ! -s "$OUT_FILE" ]; then
  echo "ERROR: qwen returned empty output" >&2
  exit 1
fi

# Drop leading blank lines, keep the rest (JSON verdict or prose answer).
RESPONSE=$(sed '/./,$!d' "$OUT_FILE")
if [ -z "$RESPONSE" ]; then
  echo "ERROR: qwen returned empty output" >&2
  exit 1
fi

printf '%s\n' "$RESPONSE"
