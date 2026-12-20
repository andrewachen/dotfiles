#!/bin/bash
# ABOUTME: Claude Code SessionEnd hook — reaps the grip process spawned by the
# ABOUTME: grip-review skill in this session and removes its PID file.

set -u

# SessionEnd JSON arrives on stdin with the session id. Hook processes do NOT
# get CLAUDE_CODE_SESSION_ID in their environment (the CLI injects that var only
# into Bash tool / MCP subprocesses), so stdin is the real source; the env var
# remains a fallback for manual invocation. With neither source the cleanup
# would silently no-op — the exact failure shape this hook once shipped with —
# so say so on stderr and exit 2 (SessionEnd surfaces stderr; it cannot block
# exit).
# Skip jq on a TTY: an interactive manual run has no piped JSON, and jq would
# block until Ctrl-D instead of reaching the env fallback below.
SESSION_ID=$([ -t 0 ] || jq -r '.session_id // empty' 2>/dev/null)
SESSION_ID="${SESSION_ID:-${CLAUDE_CODE_SESSION_ID:-}}"
if [ -z "$SESSION_ID" ]; then
  echo "cleanup-grip: no session_id in stdin JSON and no CLAUDE_CODE_SESSION_ID in env; skipping grip reap" >&2
  exit 2
fi

STATE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/claude-grip"
PID_FILE="$STATE_DIR/$SESSION_ID.pid"

if [ -f "$PID_FILE" ]; then
  # PID file format: one line per live grip, "PID STARTTIME HOST PORT ROOT".
  # A session can hold several grips (one per directory served), so reap every
  # line. Trailing fields beyond STARTTIME are only used by serve.sh's reuse
  # path; ignore them here.
  while read -r PID STARTTIME REST; do
    [ -z "$PID" ] && continue
    [ -z "$STARTTIME" ] && continue
    ACTUAL=$(awk '{print $22}' "/proc/$PID/stat" 2>/dev/null)
    if [ "$ACTUAL" = "$STARTTIME" ]; then
      kill "$PID" 2>/dev/null || true
    fi
  done < "$PID_FILE"
  rm -f "$PID_FILE"
fi

# Also clear the log file to keep ~/.cache tidy.
rm -f "$STATE_DIR/$SESSION_ID.log"

exit 0
