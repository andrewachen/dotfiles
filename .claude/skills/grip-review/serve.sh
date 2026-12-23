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

# Every pid-file mutation below (the reuse-loop prune rewrite, the spawn
# append, the sweep's orphan-file removal) takes an exclusive flock on this
# descriptor, so two serves — or a serve and a sweep — can never interleave a
# read of a pid file with a rewrite of it. Reads stay lock-free; the removal
# instead re-verifies its all-dead verdict under the lock. The lockfile itself
# is never removed: deleting it would let two processes lock different inodes
# of the same path.
exec 9>"$STATE_DIR/.lock"

# Honor GRIP_BIN for tests; default to the user's wrapper.
GRIP="${GRIP_BIN:-$HOME/bin/grip}"

# Canonical absolute file path and its directory.
FDIR=$(cd "$(dirname "$FILE")" && pwd -P)
FABS="$FDIR/$(basename "$FILE")"

# go-grip roots its file server at a directory arg itself, or at a file arg's
# parent directory, and serves that whole subtree.
# The superpowers workflow writes specs to docs/superpowers/specs/ and plans to
# docs/superpowers/plans/ — different directories under a shared ancestor. To let
# Andrew view a spec and its plan at the same time, root ONE grip at that common
# ancestor (docs/superpowers) so both are served at /specs/.. and /plans/.. by a
# single daemon. Any other markdown roots at its own directory.
#
# ROOT is the directory the grip's file server is rooted at, and ARG is what we
# hand go-grip. go-grip roots at a directory arg itself and at a file arg's
# parent, so passing the root directory itself is correct in both branches and
# keeps the launch arg, the pid record, and the printed URL naming one tree —
# reuse matches on the recorded ROOT, so those three must agree.
if { [ "$(basename "$FDIR")" = "specs" ] || [ "$(basename "$FDIR")" = "plans" ]; } \
   && [ "$(basename "$(dirname "$FDIR")")" = "superpowers" ]; then
  ROOT=$(dirname "$FDIR")
else
  ROOT="$FDIR"
fi
ARG="$ROOT"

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

# State letter from the same layout (raw field 3 -> $1 after the strip).
# Needed alongside pid_starttime because the Z filter makes a zombie's
# starttime indistinguishable from an unreadable entry.
pid_state() {
  awk '{sub(/^.*\) /, ""); print $1}' "/proc/$1/stat" 2>/dev/null
}

# The directory a grip process actually serves, read from its own cmdline:
# go-grip roots at a directory arg itself and at a file arg's parent. Empty
# when the cmdline is unreadable or the arg no longer exists on disk, so
# callers must treat the result as unverifiable, never as a match.
grip_live_root() {
  local arg
  arg=$(tr '\0' '\n' < "/proc/$1/cmdline" 2>/dev/null | tail -n 1)
  if [ -d "$arg" ]; then
    printf '%s' "$arg"
  elif [ -f "$arg" ]; then
    dirname -- "$arg"
  fi
}

# Whether a recorded owner pair (PID, starttime) is provably alive: the PID's
# current starttime matches the recorded one. A missing /proc entry or a
# zombie is definitive death; an entry that exists but cannot be read is
# unknown, which fails safe toward alive (an ambiguous owner never causes a
# kill). Callers must verify the pair is complete and numeric first.
owner_pair_alive() {
  local now
  now=$(pid_starttime "$1")
  if [ -n "$now" ]; then
    [ "$now" = "$2" ]
  else
    [ -d "/proc/$1" ] && [ "$(pid_state "$1")" != "Z" ]
  fi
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

# Reap grips in OTHER sessions' pid files whose owning CLI process is dead —
# the leak window the SessionEnd hook cannot cover (crash, SIGKILL, terminal
# close). Judgment follows the owner-liveness truth table: every liveness
# check pairs PID with /proc starttime; malformed or non-numeric lines count
# as dead without a kill; anything unreadable or ambiguous keeps the line
# (fail-safe: the worst case is a lingering orphan, never a killed live
# grip). An owner whose /proc entry is gone or is a zombie is dead — a gone
# entry is definitive, not merely unreadable; only an entry that exists but
# cannot be read counts as unknown. This session's own pid file is skipped:
# its owner — us — is alive by definition, and its own reuse loop prunes its
# dead lines. A pid file is
# removed (with its log) only when every line in it was dead or killed here;
# dead lines in surviving files stay in place for the owning session's own
# reuse loop, so the sweep never rewrites a file it is not removing. An
# already-empty pid file belongs to a session inside its spawn window and is
# left alone with its log. After signaling, termination is confirmed: a grip
# that survives the signal keeps its line and the next sweep retries.
sweep_orphans() {
  local f line p_pid p_start p_host p_port p_root p_opid p_ostart
  local gstart saw_line all_dead
  for f in "$STATE_DIR"/*.pid; do
    [ -f "$f" ] || continue
    [ "$f" = "$PID_FILE" ] && continue
    saw_line=false
    all_dead=true
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      saw_line=true
      p_opid=""
      p_ostart=""
      case "$line" in
        *$'\t'*)
          # Tab-separated record; the owner pair is written only as a
          # complete pair, so an empty 6th field means the owner is unknown.
          IFS=$'\t' read -r p_pid p_start p_host p_port p_root p_opid p_ostart <<< "$line"
          ;;
        *)
          # Legacy space-separated record: owner unknown by definition.
          read -r p_pid p_start p_host p_port p_root <<< "$line"
          ;;
      esac
      # Malformed or non-numeric: dead by definition, and never signaled.
      if ! [[ "$p_pid" =~ ^[0-9]+$ ]] || ! [[ "$p_start" =~ ^[0-9]+$ ]] \
         || [ -z "$p_host" ] || [ -z "$p_port" ] || [ -z "$p_root" ]; then
        continue
      fi
      # Grip liveness: an empty or mismatched starttime means dead or
      # recycled — the record is dead either way, and the PID is never
      # signaled on this branch (a recycled slot may hold an unrelated
      # process by now).
      gstart=$(pid_starttime "$p_pid")
      if [ -z "$gstart" ] || [ "$gstart" != "$p_start" ]; then
        continue
      fi
      # Grip alive with an absent, incomplete, non-numeric, or unreadable
      # owner: unknown — keep the line.
      if [ -z "$p_opid" ] || [ -z "$p_ostart" ] \
         || ! [[ "$p_opid" =~ ^[0-9]+$ ]] || ! [[ "$p_ostart" =~ ^[0-9]+$ ]]; then
        all_dead=false
        continue
      fi
      if owner_pair_alive "$p_opid" "$p_ostart"; then
        all_dead=false   # owner alive: keep the line
        continue
      fi
      # Owner dead or recycled (missing /proc entry, zombie, or starttime
      # mismatch against a readable entry). Re-read the grip's starttime
      # immediately before signaling to shrink the check-to-kill window; a
      # grip that exited in between is dead with no signal sent (fail-safe
      # direction).
      gstart=$(pid_starttime "$p_pid")
      if [ -z "$gstart" ] || [ "$gstart" != "$p_start" ]; then
        continue
      fi
      kill "$p_pid" 2>/dev/null
      sleep 0.2
      if kill -0 "$p_pid" 2>/dev/null; then
        all_dead=false   # survived the signal: keep the line; next sweep retries
      fi
      # else: killed during this sweep — the record counts as dead.
    done < "$f"
    if [ "$saw_line" = true ] && [ "$all_dead" = true ]; then
      # Removing by path races with the owning session's serve: it may hold a
      # freshly pruned+appended record (a live grip) that this sweep's read
      # never saw, and an unchecked rm would leave that grip untracked. Take
      # the mutation lock and re-verify that no live grip line is present
      # before removing; anything else re-runs on the next sweep.
      flock 9
      if [ -f "$f" ]; then
        live_now=false
        while IFS= read -r line; do
          [ -z "$line" ] && continue
          read -r p_pid p_start _ <<< "$line"
          if [[ "$p_pid" =~ ^[0-9]+$ ]] && [[ "$p_start" =~ ^[0-9]+$ ]] \
             && [ "$(pid_starttime "$p_pid")" = "$p_start" ]; then
            live_now=true   # a live grip appeared (or was re-stamped) meanwhile
            break
          fi
        done < "$f"
        if [ "$live_now" = false ]; then
          rm -f "$f" "${f%.pid}.log"
        fi
      fi
      flock -u 9
    fi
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
# SSO gate that reaches each one at https://p<port>.$GRIP_GATE_DOMAIN, so the
# URL names the gate instead of the grip's own plain-HTTP host:port. The domain
# is private deployment config and lives in the environment, never in this repo.
url_base() {
  if [ -n "${GRIP_GATE_DOMAIN:-}" ]; then
    echo "https://p$2.${GRIP_GATE_DOMAIN}"
  else
    echo "http://$1:$2"
  fi
}

# Reap other sessions' orphaned grips before judging our own state.
sweep_orphans

# Resolve the owner of the grips this session is responsible for. GRIP_OWNER_PID
# set (even empty) bypasses the walk: empty records no owner (tests, non-Claude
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

# Walk the existing session grips: keep the live ones, drop the dead (pruning
# the PID file), and if any live grip roots at exactly the root this file
# would get, reuse it. Ancestor roots are NOT reused: the served root must be
# deterministic (it's the directory the skill's currency scan covers), and a
# broader ancestor grip would silently expose markdown outside that scan.
#
# Kept lines whose recorded owner is not provably alive are re-stamped with
# THIS owner pair before the rewrite. The case this covers: a CLI died
# without SessionEnd, its session id was resumed, and the reused grip still
# carries the dead predecessor's pair — another session's sweep would then
# judge the grip orphaned and kill it while it is actively serving. A line
# whose recorded owner is complete and alive keeps its own pair: rewriting a
# live attribution would hide a genuinely dead co-owner from the sweep.
# Adoption upgrades legacy records into the tab format.
KEEP=""
REUSE_HOST=""
REUSE_PORT=""
REUSE_ROOT=""
USED_PORTS=" "
flock 9
if [ -f "$PID_FILE" ]; then
  while IFS= read -r LINE; do
    [ -z "$LINE" ] && continue
    P_OPID=""
    P_OSTART=""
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
    if [ -n "$OWNER_PID" ] \
       && { [ -z "$P_OPID" ] || [ -z "$P_OSTART" ] \
            || ! [[ "$P_OPID" =~ ^[0-9]+$ ]] || ! [[ "$P_OSTART" =~ ^[0-9]+$ ]] \
            || ! owner_pair_alive "$P_OPID" "$P_OSTART"; }; then
      printf -v LINE '%s\t%s\t%s\t%s\t%s\t%s\t%s' \
        "$P_PID" "$P_START" "$P_HOST" "$P_PORT" "$P_ROOT" "$OWNER_PID" "$OWNER_START"
    fi
    KEEP="${KEEP}${LINE}
"
    USED_PORTS="${USED_PORTS}${P_PORT} "
    # Reuse only when the record's root matches AND the live process's own
    # launch arg confirms it: a record can claim a root its daemon never
    # served (the record is written by whoever launched the grip), and reuse
    # would keep handing out the resulting 404 URLs. An unverifiable or
    # mismatched grip is left running (it may be actively viewed) and a fresh
    # grip is launched.
    if [ -z "$REUSE_HOST" ] && [ "$P_ROOT" = "$ROOT" ] \
       && [ "$(grip_live_root "$P_PID")" = "$ROOT" ]; then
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
flock -u 9

if [ -n "$REUSE_HOST" ]; then
  REL=${FABS#"$REUSE_ROOT"/}
  echo "$(url_base "$REUSE_HOST" "$REUSE_PORT")/$(urlpath "$REL")"
  exit 0
fi

PORT=$(pick_port)

URL=""
for ATTEMPT in 0 1 2 3 4 5 6 7 8 9; do
  TRY_PORT=$((PORT + ATTEMPT))
  case "$USED_PORTS" in
    *" $TRY_PORT "*) continue ;;  # already held by a live grip this session
  esac
  : > "$LOG_FILE"
  # 9>&- keeps the lock fd out of the daemon: an inherited fd shares the lock's
  # open file description, so a long-lived grip would keep holding (or
  # silently perturbing) the state-dir mutex for its whole lifetime.
  "$GRIP" -p "$TRY_PORT" "$ARG" >"$LOG_FILE" 2>&1 9>&- &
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
      # The append is a mutation window like the prune rewrite: a concurrent
      # sweep's removal re-verify must see this line (and no other serve's
      # rewrite may drop it), so it goes in under the lock.
      flock 9
      if [ -n "$OWNER_PID" ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$GRIP_PID" "$(pid_starttime "$GRIP_PID")" "$HOST" "$TRY_PORT" "$ROOT" "$OWNER_PID" "$OWNER_START" >> "$PID_FILE"
      else
        printf '%s\t%s\t%s\t%s\t%s\n' "$GRIP_PID" "$(pid_starttime "$GRIP_PID")" "$HOST" "$TRY_PORT" "$ROOT" >> "$PID_FILE"
      fi
      flock -u 9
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
