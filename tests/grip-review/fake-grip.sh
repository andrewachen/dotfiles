#!/bin/bash
# ABOUTME: Stand-in for ~/bin/grip used by tests. Parses -p PORT and the file arg,
# ABOUTME: optionally fails fast if the env var FAKE_GRIP_FAIL_PORT matches the requested port.

set -u

PORT=6419
FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    -p) PORT="$2"; shift 2 ;;
    -H|--host) shift 2 ;;
    -b|--browser) shift ;;
    --bounding-box|--no-reload) shift ;;
    *) FILE="$1"; shift ;;
  esac
done

# Simulate "port already bound": exit immediately when caller-specified port matches.
if [ -n "${FAKE_GRIP_FAIL_PORT:-}" ] && [ "$PORT" = "$FAKE_GRIP_FAIL_PORT" ]; then
  echo "listen tcp 0.0.0.0:$PORT: bind: address already in use" >&2
  exit 1
fi

# Record the launch arg when asked, so tests can assert what the caller would
# have handed go-grip (the real daemon roots at a dir arg itself, or at a file
# arg's parent directory).
[ -n "${FAKE_GRIP_ARG_LOG:-}" ] && printf '%s\n' "$FILE" >> "$FAKE_GRIP_ARG_LOG"

# Successful path: print a grip-shaped URL and stay alive until killed. The
# process must keep its original argv (no exec of the sleeper): the reuse tests
# read the launch arg back from /proc/<pid>/cmdline, which exec would erase.
echo "Serving on http://<lan-ip>:$PORT/$(basename "$FILE")"
CHILD=""
trap 'kill "$CHILD" 2>/dev/null; exit 0' TERM
sleep 3600 &
CHILD=$!
wait "$CHILD"
