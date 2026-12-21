#!/bin/bash
# ABOUTME: Launches ~/bin/grip in the background for a markdown file, prints a non-localhost URL,
# ABOUTME: and tracks each grip in a session-scoped state file so cleanup-grip.sh can reap them.

set -u

# Base 6700 keeps the whole 6700-7699 band clear of Chromium's blocked-port
# list (net/base/port_util.cc kRestrictedPorts): the last blocked port below it
# is 6697 (IRC+TLS) and the next above is 10080. A grip on a blocked port still
# serves fine, but Chromium refuses to fetch it with ERR_UNSAFE_PORT.
pick_port() {
  local sid="${CLAUDE_CODE_SESSION_ID:-no-session}"
  local hex
  hex=$(printf '%s' "$sid" | md5sum | cut -c1-3)
  echo $((6700 + 0x$hex % 1000))
}

if [ "${1:-}" = "--dry-run-port" ]; then
  pick_port
  exit 0
fi

FILE="${1:-}"
if [ -z "$FILE" ]; then
  echo "usage: $0 <markdown-file>  (or --dry-run-port for test inspection)" >&2
  exit 2
fi

if [ ! -f "$FILE" ]; then
  echo "grip-review: file not found: $FILE" >&2
  exit 2
fi

STATE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/claude-grip"
mkdir -p "$STATE_DIR"
PID_FILE="$STATE_DIR/${CLAUDE_CODE_SESSION_ID:-no-session}.pid"
LOG_FILE="$STATE_DIR/${CLAUDE_CODE_SESSION_ID:-no-session}.log"

# Honor GRIP_BIN for tests; default to the user's wrapper.
GRIP="${GRIP_BIN:-$HOME/bin/grip}"

# Canonical absolute file path and its directory.
FDIR=$(cd "$(dirname "$FILE")" && pwd -P)
FABS="$FDIR/$(basename "$FILE")"

# go-grip roots its file server at path.Dir(arg) and serves that whole subtree.
# The superpowers workflow writes specs to docs/superpowers/specs/ and plans to
# docs/superpowers/plans/ — different directories under a shared ancestor. To let
# Andrew view a spec and its plan at the same time, root ONE grip at that common
# ancestor (docs/superpowers) so both are served at /specs/.. and /plans/.. by a
# single daemon. Any other markdown roots at its own directory.
#
# ROOT is the directory the grip's file server is rooted at. ARG is what we hand
# go-grip; path.Dir(ARG) must equal ROOT (passing the specs/plans dir roots one
# level up at the ancestor; passing the file itself roots at the file's dir).
if { [ "$(basename "$FDIR")" = "specs" ] || [ "$(basename "$FDIR")" = "plans" ]; } \
   && [ "$(basename "$(dirname "$FDIR")")" = "superpowers" ]; then
  ROOT=$(dirname "$FDIR")
  ARG="$FDIR"
else
  ROOT="$FDIR"
  ARG="$FABS"
fi

# /proc/$pid/stat field 22 is "starttime" in clock ticks since boot.
# Pairing PID with starttime defends against PID recycling: a recycled
# PID will have a different starttime, so reuse-pruning and the SessionEnd
# hook won't accidentally signal an unrelated process.
#
# The comm field (field 2) is written "(comm)" and may itself contain spaces
# (the tmux server is the classic case), so naive whitespace field-counting
# lands on the wrong token. Stripping everything through the closing paren
# also removes the leading PID, which shifts state to $1, ppid to $2 and
# starttime to $20. A zombie's stat still exists but the process is dead for
# every purpose here, so zombies report empty like an exited/unreadable PID.
pid_starttime() {
  awk '{sub(/^.*\) /, ""); if ($1 != "Z") print $20}' "/proc/$1/stat" 2>/dev/null
}

# Parent PID from the same paren-stripped stat layout (raw field 4 -> $2).
pid_ppid() {
  awk '{sub(/^.*\) /, ""); print $2}' "/proc/$1/stat" 2>/dev/null
}

# Walk up the process tree from START_PID (default: our parent) to the Claude
# Code CLI, identified by argv[0] containing the versions install path. argv[0]
# only — full cmdline would false-match arguments that merely mention the path.
# stderr is silenced BEFORE the /proc open (redirection order matters: a process
# exiting mid-walk must not print to the hook-clean stderr).
find_claude_owner() {
  local p="${1:-$(pid_ppid $$)}" argv0 st next
  while [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -gt 1 ]; do
    argv0=""
    IFS= read -r -d '' argv0 2>/dev/null < "/proc/$p/cmdline" || argv0=""
    case "$argv0" in *claude/versions/*)
      st=$(pid_starttime "$p")
      [ -n "$st" ] && printf '%s %s' "$p" "$st"   # ancestor may exit mid-walk
      return ;;
    esac
    next=$(pid_ppid "$p"); [ "$next" = "$p" ] && break
    p="$next"
  done
}

# Percent-encode the path so chars like '#', '?', space, and multi-byte UTF-8
# in filenames don't truncate or mangle the URL. safe="/" keeps the path
# separators intact while encoding everything within each segment. Pure-bash
# substring iteration mis-encodes multi-byte chars in UTF-8 locales (it emits
# the Unicode codepoint, not the bytes), so we delegate to urllib.parse.quote.
urlpath() {
  python3 -c 'import sys, urllib.parse; sys.stdout.write(urllib.parse.quote(sys.argv[1], safe="/"))' "$1"
}

# Base URL for a grip. With GRIP_GATE_DOMAIN set, grips are published through an
# SSO gate that reaches each one at https://grip-<port>.$GRIP_GATE_DOMAIN, so the
# URL names the gate instead of the grip's own plain-HTTP host:port. The domain
# is private deployment config and lives in the environment, never in this repo.
url_base() {
  if [ -n "${GRIP_GATE_DOMAIN:-}" ]; then
    echo "https://grip-$2.${GRIP_GATE_DOMAIN}"
  else
    echo "http://$1:$2"
  fi
}

# Walk the existing session grips: keep the live ones, drop the dead (pruning
# the PID file), and if any live grip roots at exactly the root this file
# would get, reuse it. Ancestor roots are NOT reused: the served root must be
# deterministic (it's the directory the skill's currency scan covers), and a
# broader ancestor grip would silently expose markdown outside that scan.
KEEP=""
REUSE_HOST=""
REUSE_PORT=""
REUSE_ROOT=""
USED_PORTS=" "
if [ -f "$PID_FILE" ]; then
  while IFS= read -r LINE; do
    [ -z "$LINE" ] && continue
    P_OPID=""
    case "$LINE" in
      *$'\t'*)
        # Tab-separated record. The owner pair is written only as a complete
        # pair, so an empty 6th field means the owner is unknown.
        IFS=$'\t' read -r P_PID P_START P_HOST P_PORT P_ROOT P_OPID P_OSTART <<< "$LINE"
        ;;
      *)
        # Legacy space-separated record: owner unknown by definition.
        read -r P_PID P_START P_HOST P_PORT P_ROOT <<< "$LINE"
        ;;
    esac
    [ -z "$P_PID" ] && continue
    if [ "$(pid_starttime "$P_PID")" != "$P_START" ]; then
      continue  # dead or recycled — prune
    fi
    # Re-emit the line verbatim: a live record passes through in the exact
    # format it was read in (legacy lines stay legacy).
    KEEP="${KEEP}${LINE}
"
    USED_PORTS="${USED_PORTS}${P_PORT} "
    if [ -z "$REUSE_HOST" ] && [ "$P_ROOT" = "$ROOT" ]; then
      REUSE_HOST="$P_HOST"; REUSE_PORT="$P_PORT"; REUSE_ROOT="$P_ROOT"
    fi
  done < "$PID_FILE"
fi

# Rewrite the PID file with only the live grips. With nothing live, remove the
# file rather than leaving an empty one: the spawn site below recreates it on
# its append.
if [ -n "$KEEP" ]; then
  printf '%s' "$KEEP" > "$PID_FILE"
elif [ -f "$PID_FILE" ]; then
  rm -f "$PID_FILE"
fi

if [ -n "$REUSE_HOST" ]; then
  REL=${FABS#"$REUSE_ROOT"/}
  echo "$(url_base "$REUSE_HOST" "$REUSE_PORT")/$(urlpath "$REL")"
  exit 0
fi

PORT=$(pick_port)

# Resolve the owner of the grip we are about to spawn. GRIP_OWNER_PID set
# (even empty) bypasses the walk: empty records no owner (tests, non-Claude
# callers), non-empty overrides the walk with an explicit owner — its
# starttime comes from GRIP_OWNER_START when set, otherwise /proc. An
# unreadable owner PID drops BOTH fields; a pair is never written incomplete.
# Unset, the ancestor walk decides.
OWNER_PID=""
OWNER_START=""
if [ "${GRIP_OWNER_PID+set}" = "set" ]; then
  if [ -n "$GRIP_OWNER_PID" ]; then
    OWNER_PID="$GRIP_OWNER_PID"
    OWNER_START="${GRIP_OWNER_START:-$(pid_starttime "$GRIP_OWNER_PID")}"
    [ -z "$OWNER_START" ] && OWNER_PID=""
  fi
else
  OWNER_PAIR=$(find_claude_owner)
  if [ -n "$OWNER_PAIR" ]; then
    OWNER_PID=${OWNER_PAIR% *}
    OWNER_START=${OWNER_PAIR#* }
  fi
fi

URL=""
for ATTEMPT in 0 1 2 3 4 5 6 7 8 9; do
  TRY_PORT=$((PORT + ATTEMPT))
  case "$USED_PORTS" in
    *" $TRY_PORT "*) continue ;;  # already held by a live grip this session
  esac
  : > "$LOG_FILE"
  "$GRIP" -p "$TRY_PORT" "$ARG" >"$LOG_FILE" 2>&1 &
  GRIP_PID=$!
  sleep 0.5

  if kill -0 "$GRIP_PID" 2>/dev/null; then
    # Parse only the host from go-grip's banner; we already know the port, and
    # the banner path points at ARG (a directory in the superpowers case), not
    # the file we want to surface — so we build the file URL ourselves.
    HOSTPORT=$(grep -oE 'http://[^/[:space:]]+' "$LOG_FILE" | head -1)
    HOSTPORT=${HOSTPORT#http://}
    HOST=${HOSTPORT%:*}
    if [ -n "$HOST" ]; then
      if [ -n "$OWNER_PID" ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$GRIP_PID" "$(pid_starttime "$GRIP_PID")" "$HOST" "$TRY_PORT" "$ROOT" "$OWNER_PID" "$OWNER_START" >> "$PID_FILE"
      else
        printf '%s\t%s\t%s\t%s\t%s\n' "$GRIP_PID" "$(pid_starttime "$GRIP_PID")" "$HOST" "$TRY_PORT" "$ROOT" >> "$PID_FILE"
      fi
      REL=${FABS#"$ROOT"/}
      URL="$(url_base "$HOST" "$TRY_PORT")/$(urlpath "$REL")"
      break
    fi
    # Process alive but no parseable host — kill and treat as failure.
    kill "$GRIP_PID" 2>/dev/null
  fi
  GRIP_PID=""
done

if [ -z "$URL" ]; then
  echo "grip-review: could not launch grip after 10 port attempts starting at $PORT; see $LOG_FILE" >&2
  exit 1
fi

echo "$URL"
