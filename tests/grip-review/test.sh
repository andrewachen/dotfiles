#!/bin/bash
# ABOUTME: Tests for .claude/skills/grip-review/serve.sh — overrides PATH to use
# ABOUTME: fake-grip.sh, asserts deterministic port, PID file, URL extraction, retry behavior.

set -u

DOTFILES="$(cd "$(dirname "$0")/../.." && pwd)"
SERVE="$DOTFILES/.claude/skills/grip-review/serve.sh"
FAKE_BIN="$(mktemp -d)"
cp "$DOTFILES/tests/grip-review/fake-grip.sh" "$FAKE_BIN/grip"
export PATH="$FAKE_BIN:$PATH"

# Isolate state to a temp dir so tests don't fight ~/.cache.
export XDG_CACHE_HOME="$(mktemp -d)"
export CLAUDE_CODE_SESSION_ID="test-session-deterministic"
# Pin the owner to "none" for every serve call below: the suite may run inside
# a Claude Code session, whose real claude/versions ancestor would otherwise
# make the owner walk (and thus every pid file) environment-dependent. Tests
# that exercise the walk unset it explicitly.
export GRIP_OWNER_PID=""
export GRIP_BIN="$FAKE_BIN/grip"  # serve.sh will honor this for testability
# fake-grip appends the launch arg it was handed here, so tests can assert
# what the caller would have given the real go-grip.
export FAKE_GRIP_ARG_LOG="$FAKE_BIN/grip-args.log"
# serve.sh prints https://p<port>.$GRIP_GATE_DOMAIN/... when this is set.
# The suite uses a reserved example domain; the real one lives in private config.
export GRIP_GATE_DOMAIN="gate.example.test"

# PIDs spawned by individual tests that outlive them (owner sleepers, walk
# ancestors); the EXIT trap reaps them as a backstop to each test's own tail.
KILL_LIST=""

cleanup() {
  rm -rf "$FAKE_BIN" "$XDG_CACHE_HOME"
  # Reap any lingering fake-grips spawned by the suite.
  pkill -f "$FAKE_BIN/grip" 2>/dev/null || true
  # Reap the spaced-comm sleep copy used by the /proc helper tests.
  pkill -f "$FAKE_BIN/tmux: server" 2>/dev/null || true
  # The stubborn-grip fixture traps TERM, so KILL_LIST's plain kill cannot
  # reap it; SIGKILL by path instead.
  pkill -9 -f "$FAKE_BIN/stubborn-grip" 2>/dev/null || true
  for p in $KILL_LIST; do
    kill "$p" 2>/dev/null || true
  done
}
trap cleanup EXIT

PASS=0
FAIL=0
assert_eq() {
  if [ "$2" = "$3" ]; then
    PASS=$((PASS+1))
    echo "  PASS: $1"
  else
    FAIL=$((FAIL+1))
    echo "  FAIL: $1 — expected '$3', got '$2'"
  fi
}
assert_contains() {
  if echo "$2" | grep -qF "$3"; then
    PASS=$((PASS+1))
    echo "  PASS: $1"
  else
    FAIL=$((FAIL+1))
    echo "  FAIL: $1 — expected to contain '$3', got '$2'"
  fi
}

# --- Test: /proc helpers read spaced comms and treat zombies as dead ---
# serve.sh is a script, not a sourceable library, so the test extracts the
# /proc helper definitions (function head through its column-0 closing brace)
# and evaluates them in a fresh shell.
PROC_HELPERS="$FAKE_BIN/proc-helpers.sh"
awk '/^pid_starttime\(\)/,/^}$/' "$SERVE" > "$PROC_HELPERS"
awk '/^pid_ppid\(\)/,/^}$/' "$SERVE" >> "$PROC_HELPERS"

cat > "$FAKE_BIN/proc-scenario.sh" <<'EOF'
# Exercises the /proc helpers against live /proc ground truth and prints
# KEY=VALUE lines for the harness to assert on.
source "$1"
BIN_DIR="$2"

# comm comes from the executable's FILENAME, not argv[0]: exec -a only rewrites
# cmdline. A copy of sleep named "tmux: server" reproduces tmux's spaced comm.
cp /bin/sleep "$BIN_DIR/tmux: server"
"$BIN_DIR/tmux: server" 300 &
SP=$!
sleep 0.3
printf 'SPACED_ST=%s\n' "$(pid_starttime "$SP")"
printf 'SPACED_PPID=%s\n' "$(pid_ppid "$SP")"
# Ground truth with an independent paren regex: dropping "(comm)" but keeping
# the leading PID shifts state to token 2, ppid to token 3, starttime to
# token 21 (the hardened helpers strip through the closing paren, which also
# removes the PID and shifts everything one token earlier).
printf 'EXPECT_ST=%s\n' "$(awk '{sub(/\([^)]*\) /, ""); print $21}' "/proc/$SP/stat")"
printf 'EXPECT_PPID=%s\n' "$(awk '{sub(/\([^)]*\) /, ""); print $3}' "/proc/$SP/stat")"
kill "$SP" 2>/dev/null

# A fully dead (reaped) PID must read empty.
sleep 0.1 &
DEAD=$!
wait "$DEAD"
printf 'DEAD_ST=%s\n' "$(pid_starttime "$DEAD")"

# A zombie: the forked child exits immediately and the parent neither reaps
# nor exits for a while, so the zombie is stable while we read it. Poll for
# the pid file instead of trusting a fixed sleep, and report the fixture's
# PID and state so the harness can verify a real zombie before judging the
# starttime read.
python3 -c 'import os, sys, time
pid = os.fork()
if pid == 0:
    os._exit(0)
open(sys.argv[1], "w").write(str(pid) + "\n")
time.sleep(5)' "$BIN_DIR/zombie.pid" &
PYWRAP=$!
ZPID=""
i=0
while [ "$i" -lt 50 ]; do
  if [ -s "$BIN_DIR/zombie.pid" ]; then
    ZPID=$(cat "$BIN_DIR/zombie.pid")
    break
  fi
  sleep 0.1
  i=$((i + 1))
done
ZSTATE=$(awk '{sub(/^.*\) /, ""); print $1}' "/proc/$ZPID/stat" 2>/dev/null)
printf 'ZPID=%s\n' "$ZPID"
printf 'ZSTATE=%s\n' "$ZSTATE"
printf 'ZOMBIE_ST=%s\n' "$(pid_starttime "$ZPID")"
kill "$PYWRAP" 2>/dev/null
wait "$PYWRAP" 2>/dev/null
EOF

SCEN_OUT=$(bash "$FAKE_BIN/proc-scenario.sh" "$PROC_HELPERS" "$FAKE_BIN")
scen_val() { printf '%s\n' "$SCEN_OUT" | sed -n "s/^$1=//p"; }

await_file() {
  # Poll up to ~5s for a file to appear AND carry content: a backgrounded
  # serve writes its pid line and URL asynchronously, and an empty file is
  # not a usable record.
  local i=0
  while [ ! -s "$1" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -s "$1" ]
}

SPACED_ST=$(scen_val SPACED_ST)
if [ -n "$SPACED_ST" ] && [ "$SPACED_ST" -gt 0 ] 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: spaced-comm starttime is a positive integer"
else
  FAIL=$((FAIL+1)); echo "  FAIL: spaced-comm starttime not a positive integer ('$SPACED_ST')"
fi
assert_eq "spaced-comm starttime equals paren-stripped field 22" "$SPACED_ST" "$(scen_val EXPECT_ST)"
assert_eq "pid_ppid returns the real ppid despite spaced comm" "$(scen_val SPACED_PPID)" "$(scen_val EXPECT_PPID)"
ZOMBIE_PID=$(scen_val ZPID)
if [ -n "$ZOMBIE_PID" ]; then
  PASS=$((PASS+1)); echo "  PASS: zombie fixture produced a PID"
else
  FAIL=$((FAIL+1)); echo "  FAIL: zombie fixture produced no PID"
fi
assert_eq "zombie fixture process is in state Z" "$(scen_val ZSTATE)" "Z"
assert_eq "zombie PID yields empty starttime" "$(scen_val ZOMBIE_ST)" ""
assert_eq "dead PID yields empty starttime" "$(scen_val DEAD_ST)" ""

# --- Test: --dry-run-port mode emits deterministic port for a given session id ---
PORT_A=$(CLAUDE_CODE_SESSION_ID=fixed-id-A "$SERVE" --dry-run-port)
PORT_B=$(CLAUDE_CODE_SESSION_ID=fixed-id-A "$SERVE" --dry-run-port)
PORT_C=$(CLAUDE_CODE_SESSION_ID=fixed-id-B "$SERVE" --dry-run-port)

assert_eq "same session id -> same port"     "$PORT_A" "$PORT_B"
# Different session ids should (almost always) differ; the two fixed ids above
# are chosen to verify both md5 buckets — if this ever fails, change one id.
if [ "$PORT_A" != "$PORT_C" ]; then
  PASS=$((PASS+1)); echo "  PASS: different session ids -> different ports"
else
  FAIL=$((FAIL+1)); echo "  FAIL: different session ids -> different ports (both $PORT_A)"
fi

# Port must fall in expected range (shifted above Chromium's blocked-port list;
# the last blocked port below this band is 6697).
if [ "$PORT_A" -ge 6700 ] && [ "$PORT_A" -le 7699 ]; then
  PASS=$((PASS+1)); echo "  PASS: port in 6700-7699 range"
else
  FAIL=$((FAIL+1)); echo "  FAIL: port $PORT_A out of range 6700-7699"
fi

# --- Test: launch grip, capture URL, write PID file ---
MD=$(mktemp --suffix=.md)
echo "# hello" > "$MD"

URL=$("$SERVE" "$MD")
assert_contains "URL printed to stdout" "$URL" "https://p"
# The gate reaches a grip by hostname p<port>.gate.example.test, so the
# URL carries the port in the hostname and the port is one serve.sh can pick.
if echo "$URL" | grep -Eq '^https://p[0-9]{4}\.gate\.example\.test/'; then
  PASS=$((PASS+1)); echo "  PASS: URL host is p<port>.gate.example.test"
else
  FAIL=$((FAIL+1)); echo "  FAIL: URL host is not p<port>.gate.example.test: $URL"
fi
URL_PORT=$(echo "$URL" | sed -E 's#^https://p([0-9]+)\..*#\1#')
if [ "$URL_PORT" -ge 6700 ] && [ "$URL_PORT" -le 7708 ]; then
  PASS=$((PASS+1)); echo "  PASS: URL port within the gate's 6700-7708 band"
else
  FAIL=$((FAIL+1)); echo "  FAIL: URL port $URL_PORT outside the gate's 6700-7708 band"
fi

PID_FILE="$XDG_CACHE_HOME/claude-grip/$CLAUDE_CODE_SESSION_ID.pid"
if [ -f "$PID_FILE" ]; then
  PASS=$((PASS+1)); echo "  PASS: PID file created"
  # PID file format is "PID STARTTIME" — read just the PID.
  GRIP_PID=$(awk '{print $1}' "$PID_FILE")
  if kill -0 "$GRIP_PID" 2>/dev/null; then
    PASS=$((PASS+1)); echo "  PASS: grip process alive"
  else
    FAIL=$((FAIL+1)); echo "  FAIL: grip process not alive (pid $GRIP_PID)"
  fi
  # PID file is tab-separated: PID, STARTTIME, HOST, PORT, ROOT — the owner
  # pair follows as fields 6-7 only when the owning process is known.
  FIELDS=$(awk -F'\t' '{print NF}' "$PID_FILE")
  assert_eq "PID file has 5 tab-fields (pid+starttime+host+port+dir)" "$FIELDS" "5"
else
  FAIL=$((FAIL+1)); echo "  FAIL: PID file not at $PID_FILE"
fi

# Clean up this test's grip so subsequent tests start fresh.
[ -f "$PID_FILE" ] && kill "$(awk '{print $1}' "$PID_FILE")" 2>/dev/null
rm -f "$PID_FILE"
rm -f "$MD"

# --- Test: re-invocation with a sibling file reuses the live grip ---
# go-grip already serves every .md in the launch directory at its relative URL
# path, so a second review gate on a sibling file does not need a fresh process.
DIR_SIB=$(mktemp -d)
MD2A="$DIR_SIB/a.md"; echo "# a" > "$MD2A"
MD2B="$DIR_SIB/b.md"; echo "# b" > "$MD2B"

URL_2A=$("$SERVE" "$MD2A")
PID_FILE="$XDG_CACHE_HOME/claude-grip/$CLAUDE_CODE_SESSION_ID.pid"
FIRST_PID=$(awk '{print $1}' "$PID_FILE")

URL_2B=$("$SERVE" "$MD2B")
SECOND_PID=$(awk '{print $1}' "$PID_FILE")

assert_eq "sibling re-invocation reuses PID" "$FIRST_PID" "$SECOND_PID"

assert_contains "sibling URL points to second file" "$URL_2B" "/b.md"

# Exactly one URL line — the reuse path must not double-emit.
REUSE_URL_LINES=$(printf '%s\n' "$URL_2B" | grep -c '^http')
assert_eq "sibling reuse emits one URL line" "$REUSE_URL_LINES" "1"

if kill -0 "$FIRST_PID" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: grip still alive after sibling reuse"
else
  FAIL=$((FAIL+1)); echo "  FAIL: grip died after sibling reuse"
fi

kill "$FIRST_PID" 2>/dev/null
rm -rf "$DIR_SIB"
rm -f "$PID_FILE"

# --- Test: reuse path percent-encodes URL-reserved chars in sibling names ---
# The launch path echoes go-grip's own URL (already escaped); the reuse path
# builds the URL itself and must encode chars like '#', '?', and space so the
# browser doesn't truncate at a fragment / query / whitespace.
DIR_ENC=$(mktemp -d)
echo "# seed" > "$DIR_ENC/seed.md"
"$SERVE" "$DIR_ENC/seed.md" >/dev/null
ENC_PID=$(awk '{print $1}' "$PID_FILE")

HASH_NAME='a#b.md'
echo "# hash" > "$DIR_ENC/$HASH_NAME"
URL_HASH=$("$SERVE" "$DIR_ENC/$HASH_NAME")
assert_contains "# in sibling filename encoded to %23" "$URL_HASH" "/a%23b.md"

SPACE_NAME='plan v2.md'
echo "# space" > "$DIR_ENC/$SPACE_NAME"
URL_SPACE=$("$SERVE" "$DIR_ENC/$SPACE_NAME")
assert_contains "space in sibling filename encoded to %20" "$URL_SPACE" "/plan%20v2.md"

# Multi-byte UTF-8 must encode per-byte, not per-codepoint. 'é' is 0xC3 0xA9.
UTF8_NAME='café.md'
echo "# utf8" > "$DIR_ENC/$UTF8_NAME"
URL_UTF8=$("$SERVE" "$DIR_ENC/$UTF8_NAME")
assert_contains "UTF-8 sibling filename encoded per byte" "$URL_UTF8" "/caf%C3%A9.md"

kill "$ENC_PID" 2>/dev/null
rm -rf "$DIR_ENC"
rm -f "$PID_FILE"

# --- Test: re-invocation in a different directory adds a second grip ---
# Both grips must stay alive so a spec (one dir) and a plan (another dir) can be
# reviewed at the same time. The PID file tracks one line per live grip.
DIR_X=$(mktemp -d); DIR_Y=$(mktemp -d)
MD_X="$DIR_X/x.md"; echo "# x" > "$MD_X"
MD_Y="$DIR_Y/y.md"; echo "# y" > "$MD_Y"

# Same invariant as the superpowers block, plain-directory branch: whatever
# ROOT the file computes, the grip must be handed that directory itself.
rm -f "$FAKE_GRIP_ARG_LOG"
"$SERVE" "$MD_X" >/dev/null
FIRST_PID=$(awk 'NR==1{print $1}' "$PID_FILE")
assert_eq "plain file: grip launched on its recorded root" \
  "$(cat "$FAKE_GRIP_ARG_LOG" 2>/dev/null)" "$(awk -F'\t' 'NR==1{print $5}' "$PID_FILE")"

"$SERVE" "$MD_Y" >/dev/null
SECOND_PID=$(awk 'NR==2{print $1}' "$PID_FILE")

PID_LINES=$(grep -c . "$PID_FILE")
assert_eq "different dir -> PID file has 2 grip lines" "$PID_LINES" "2"

if [ -n "$FIRST_PID" ] && [ "$FIRST_PID" != "$SECOND_PID" ]; then
  PASS=$((PASS+1)); echo "  PASS: different-dir invocation adds a distinct grip"
else
  FAIL=$((FAIL+1)); echo "  FAIL: second grip not distinct (first=$FIRST_PID second=$SECOND_PID)"
fi

sleep 0.2
if kill -0 "$FIRST_PID" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: first grip still alive after different-dir invocation"
else
  FAIL=$((FAIL+1)); echo "  FAIL: first grip was killed on different-dir invocation ($FIRST_PID)"
fi
if kill -0 "$SECOND_PID" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: second grip alive"
else
  FAIL=$((FAIL+1)); echo "  FAIL: second grip not alive ($SECOND_PID)"
fi

kill "$FIRST_PID" "$SECOND_PID" 2>/dev/null
rm -rf "$DIR_X" "$DIR_Y"
rm -f "$PID_FILE"

# --- Test: superpowers spec + plan share ONE grip rooted at docs/superpowers ---
# brainstorming writes docs/superpowers/specs/<topic>-design.md and writing-plans
# writes docs/superpowers/plans/<feature>.md — different dirs but a common
# ancestor. Rooting one grip at that ancestor serves both at /specs/.. and
# /plans/.. so the spec stays live while the plan is reviewed.
SP_ROOT=$(mktemp -d)/docs/superpowers
mkdir -p "$SP_ROOT/specs" "$SP_ROOT/plans"
SPEC="$SP_ROOT/specs/2026-05-30-thing-design.md"; echo "# spec" > "$SPEC"
PLAN="$SP_ROOT/plans/2026-05-30-thing.md"; echo "# plan" > "$PLAN"

# go-grip roots its file server at a directory arg itself, so the arg it was
# launched with must equal the root recorded in the pid file. If they differ,
# the printed /specs/ and /plans/ URLs 404, and reuse keeps handing them out.
rm -f "$FAKE_GRIP_ARG_LOG"

URL_SPEC=$("$SERVE" "$SPEC")
SPEC_PID=$(awk 'NR==1{print $1}' "$PID_FILE")
URL_PLAN=$("$SERVE" "$PLAN")
PLAN_PID=$(awk 'NR==1{print $1}' "$PID_FILE")

LAUNCHED_ARG=$(cat "$FAKE_GRIP_ARG_LOG" 2>/dev/null)
RECORDED_ROOT=$(awk 'NR==1{print $5}' "$PID_FILE")
assert_eq "grip launch arg equals the recorded served root" "$LAUNCHED_ARG" "$RECORDED_ROOT"

assert_contains "spec URL is under /specs/"  "$URL_SPEC" "/specs/2026-05-30-thing-design.md"
assert_contains "plan URL is under /plans/"  "$URL_PLAN" "/plans/2026-05-30-thing.md"
assert_eq "spec and plan reuse the same grip PID" "$SPEC_PID" "$PLAN_PID"

SP_LINES=$(grep -c . "$PID_FILE")
assert_eq "superpowers spec+plan -> single grip line" "$SP_LINES" "1"

# Both URLs must share host:port (same daemon).
SPEC_HP=$(echo "$URL_SPEC" | sed -E 's#https://([^/]+)/.*#\1#')
PLAN_HP=$(echo "$URL_PLAN" | sed -E 's#https://([^/]+)/.*#\1#')
assert_eq "spec and plan share host:port" "$SPEC_HP" "$PLAN_HP"

if kill -0 "$SPEC_PID" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: shared grip alive after serving plan"
else
  FAIL=$((FAIL+1)); echo "  FAIL: shared grip died ($SPEC_PID)"
fi

kill "$SPEC_PID" 2>/dev/null
rm -rf "$SP_ROOT"
rm -f "$PID_FILE"

# --- Test: reuse verifies the live grip's REAL root against the record ---
# A pid record can lie about what its daemon serves: it may claim an ancestor
# while the process was handed a subdirectory and serves flat paths. A
# record's root alone cannot be trusted — the live process's launch arg must
# confirm it, otherwise reuse keeps handing out 404 URLs from a mis-rooted
# daemon. A mismatched grip is left running (it may be actively viewed) and a
# fresh, correctly rooted grip is launched instead.
BUG_BASE=$(mktemp -d)/docs/superpowers
mkdir -p "$BUG_BASE/specs"
BUG_SPEC="$BUG_BASE/specs/old-bug-design.md"; echo "# bug" > "$BUG_SPEC"
"$FAKE_BIN/grip" -p 6908 "$BUG_BASE/specs" > "$XDG_CACHE_HOME/claude-grip/old-bug.log" 2>&1 &
BUG_GRIP=$!
KILL_LIST="$KILL_LIST $BUG_GRIP"
sleep 0.2
BUG_PID_FILE="$XDG_CACHE_HOME/claude-grip/old-bug.pid"
# Old-shape record: live daemon rooted at specs/, record claims the ancestor.
printf '%s\t%s\t%s\t%s\t%s\n' \
  "$BUG_GRIP" "$(awk '{sub(/\([^)]*\) /, ""); print $21}' "/proc/$BUG_GRIP/stat")" "<lan-ip>" "6908" "$BUG_BASE" > "$BUG_PID_FILE"

URL_BUG=$(CLAUDE_CODE_SESSION_ID=old-bug "$SERVE" "$BUG_SPEC")
BUG_PID_FILE="$XDG_CACHE_HOME/claude-grip/old-bug.pid"
# The mis-rooted line stays (its grip is alive); the fresh grip is line 2.
NEW_GRIP=$(awk -F'\t' 'NR==2{print $1}' "$BUG_PID_FILE")
if [ -n "$NEW_GRIP" ] && [ "$NEW_GRIP" != "$BUG_GRIP" ]; then
  PASS=$((PASS+1)); echo "  PASS: mis-rooted record was not reused; fresh grip launched"
else
  FAIL=$((FAIL+1)); echo "  FAIL: mis-rooted record was reused (pid $NEW_GRIP)"
fi
assert_contains "fresh grip serves the nested spec URL" "$URL_BUG" "/specs/old-bug-design.md"
assert_eq "both grips tracked after the mismatch" "$(grep -c . "$BUG_PID_FILE")" "2"

kill "$NEW_GRIP" "$BUG_GRIP" 2>/dev/null
rm -rf "$BUG_BASE"
rm -f "$BUG_PID_FILE" "$XDG_CACHE_HOME/claude-grip/old-bug.log"

# --- Test: reuse requires an EXACT root match, not merely an ancestor ---
# The skill scans the directory go-grip will root at before serving; if a
# broader-rooted grip (e.g. rooted at docs/) were reused for a deeper file
# (docs/superpowers/specs/x.md), markdown outside the scanned root would be
# served unchecked. So a grip rooted at a parent dir must NOT be reused for
# a file in a subdirectory: a second grip rooted at the subdir is launched.
DIR_PAR=$(mktemp -d)
mkdir -p "$DIR_PAR/sub"
echo "# parent" > "$DIR_PAR/a.md"
echo "# deep" > "$DIR_PAR/sub/b.md"

"$SERVE" "$DIR_PAR/a.md" >/dev/null
PAR_PID=$(awk 'NR==1{print $1}' "$PID_FILE")

URL_DEEP=$("$SERVE" "$DIR_PAR/sub/b.md")
DEEP_PID=$(awk 'NR==2{print $1}' "$PID_FILE")

assert_contains "deep file served from its own dir" "$URL_DEEP" "/b.md"
if [ -n "$DEEP_PID" ] && [ "$DEEP_PID" != "$PAR_PID" ]; then
  PASS=$((PASS+1)); echo "  PASS: subdir file gets its own grip (no ancestor reuse)"
else
  FAIL=$((FAIL+1)); echo "  FAIL: ancestor-rooted grip was reused (pid $DEEP_PID)"
fi

if kill -0 "$PAR_PID" 2>/dev/null && kill -0 "$DEEP_PID" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: both grips alive after exact-root split"
else
  FAIL=$((FAIL+1)); echo "  FAIL: a grip died after exact-root split"
fi

kill "$PAR_PID" "$DEEP_PID" 2>/dev/null
rm -rf "$DIR_PAR"
rm -f "$PID_FILE"

# --- Test: stale PID file with mismatched starttime does NOT kill unrelated process ---
sleep 60 &
VICTIM=$!
mkdir -p "$XDG_CACHE_HOME/claude-grip"
VICT_PID_FILE="$XDG_CACHE_HOME/claude-grip/stale-victim.pid"
# Real starttimes are millions of clock ticks; "1" cannot match.
echo "$VICTIM 1" > "$VICT_PID_FILE"

MD_VICT=$(mktemp --suffix=.md); echo "# v" > "$MD_VICT"
CLAUDE_CODE_SESSION_ID=stale-victim "$SERVE" "$MD_VICT" >/dev/null

if kill -0 "$VICTIM" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: stale PID+starttime did not kill victim"
else
  FAIL=$((FAIL+1)); echo "  FAIL: victim process was killed by stale PID file"
fi

# Cleanup: kill the victim sleep and the new grip started by the call above.
kill "$VICTIM" 2>/dev/null
[ -f "$VICT_PID_FILE" ] && kill "$(awk '{print $1}' "$VICT_PID_FILE")" 2>/dev/null
rm -f "$VICT_PID_FILE" "$MD_VICT"

# --- Test: port collision triggers retry on next port ---
MD4=$(mktemp --suffix=.md); echo "# c" > "$MD4"
PRIMARY=$(CLAUDE_CODE_SESSION_ID=collision-session "$SERVE" --dry-run-port)
export FAKE_GRIP_FAIL_PORT="$PRIMARY"
URL_C=$(CLAUDE_CODE_SESSION_ID=collision-session "$SERVE" "$MD4")
unset FAKE_GRIP_FAIL_PORT

assert_contains "retry produced a URL" "$URL_C" "https://p"
# Retry should land on PRIMARY+1
EXPECTED_PORT=$((PRIMARY + 1))
assert_contains "retry used next port" "$URL_C" "https://p$EXPECTED_PORT.gate.example.test/"

# Regression check: serve.sh must emit exactly ONE URL line on stdout
# (caught a bug where the retry loop and the old single-shot extraction
# both echoed, producing two URLs per successful invocation).
URL_LINES=$(printf '%s\n' "$URL_C" | grep -c '^http')
assert_eq "single URL line on stdout" "$URL_LINES" "1"

# Cleanup
RETRY_PID_FILE="$XDG_CACHE_HOME/claude-grip/collision-session.pid"
[ -f "$RETRY_PID_FILE" ] && kill "$(awk '{print $1}' "$RETRY_PID_FILE")" 2>/dev/null
rm -f "$RETRY_PID_FILE" "$MD4"

# --- Test: cleanup-grip.sh kills the session's grip and removes the PID file ---
HOOK="$DOTFILES/.claude/hooks/cleanup-grip.sh"
MD5=$(mktemp --suffix=.md); echo "# d" > "$MD5"
CLAUDE_CODE_SESSION_ID=cleanup-test "$SERVE" "$MD5" >/dev/null
CLEAN_PID_FILE="$XDG_CACHE_HOME/claude-grip/cleanup-test.pid"
CLEAN_PID=$(awk '{print $1}' "$CLEAN_PID_FILE")

# The real hook process gets the session id ONLY via stdin JSON — hook env
# carries no CLAUDE_CODE_SESSION_ID (checked in the CLI's /proc environ).
# Invoke it the way Claude Code does: no session-id env var.
echo '{"session_id":"cleanup-test"}' | env -u CLAUDE_CODE_SESSION_ID "$HOOK"

sleep 0.2
if kill -0 "$CLEAN_PID" 2>/dev/null; then
  FAIL=$((FAIL+1)); echo "  FAIL: hook did not kill grip ($CLEAN_PID)"
else
  PASS=$((PASS+1)); echo "  PASS: hook killed grip"
fi
if [ -f "$CLEAN_PID_FILE" ]; then
  FAIL=$((FAIL+1)); echo "  FAIL: hook did not remove PID file"
else
  PASS=$((PASS+1)); echo "  PASS: hook removed PID file"
fi
# The hook must resolve BOTH cleanup targets (pid file and log) from the same
# session id — a second source for either re-introduces the env-var bug.
CLEAN_LOG_FILE="$XDG_CACHE_HOME/claude-grip/cleanup-test.log"
if [ -f "$CLEAN_LOG_FILE" ]; then
  FAIL=$((FAIL+1)); echo "  FAIL: hook did not remove log file"
else
  PASS=$((PASS+1)); echo "  PASS: hook removed log file"
fi

rm -f "$MD5"

# --- Test: cleanup-grip.sh reaps ALL of a session's grips ---
# A session can hold several grips (e.g. one per general dir). The hook must
# kill every tracked grip, not just the first line of the PID file.
MG_A=$(mktemp -d); MG_B=$(mktemp -d)
echo "# a" > "$MG_A/a.md"; echo "# b" > "$MG_B/b.md"
CLAUDE_CODE_SESSION_ID=multi-clean "$SERVE" "$MG_A/a.md" >/dev/null
CLAUDE_CODE_SESSION_ID=multi-clean "$SERVE" "$MG_B/b.md" >/dev/null
MG_PID_FILE="$XDG_CACHE_HOME/claude-grip/multi-clean.pid"
MG_PID1=$(awk 'NR==1{print $1}' "$MG_PID_FILE")
MG_PID2=$(awk 'NR==2{print $1}' "$MG_PID_FILE")

echo '{"session_id":"multi-clean"}' | env -u CLAUDE_CODE_SESSION_ID "$HOOK"
sleep 0.2

if kill -0 "$MG_PID1" 2>/dev/null || kill -0 "$MG_PID2" 2>/dev/null; then
  FAIL=$((FAIL+1)); echo "  FAIL: hook left a grip alive ($MG_PID1 / $MG_PID2)"
else
  PASS=$((PASS+1)); echo "  PASS: hook reaped all session grips"
fi
if [ -f "$MG_PID_FILE" ]; then
  FAIL=$((FAIL+1)); echo "  FAIL: hook did not remove multi-grip PID file"
else
  PASS=$((PASS+1)); echo "  PASS: hook removed multi-grip PID file"
fi
kill "$MG_PID1" "$MG_PID2" 2>/dev/null
rm -rf "$MG_A" "$MG_B"

# --- Test: hook reaps via the env fallback when stdin has no JSON ---
# Manual invocation path: empty stdin, session id from the environment only.
MD7=$(mktemp --suffix=.md); echo "# f" > "$MD7"
CLAUDE_CODE_SESSION_ID=env-fallback "$SERVE" "$MD7" >/dev/null
FB_PID_FILE="$XDG_CACHE_HOME/claude-grip/env-fallback.pid"
FB_PID=$(awk '{print $1}' "$FB_PID_FILE")

CLAUDE_CODE_SESSION_ID=env-fallback "$HOOK" </dev/null >/dev/null 2>&1
FB_HOOK_RC=$?
sleep 0.2
if [ "$FB_HOOK_RC" -eq 0 ] && ! kill -0 "$FB_PID" 2>/dev/null && [ ! -f "$FB_PID_FILE" ]; then
  PASS=$((PASS+1)); echo "  PASS: env fallback reaped grip and removed PID file"
else
  FAIL=$((FAIL+1)); echo "  FAIL: env fallback path (rc=$FB_HOOK_RC pid=$FB_PID)"
fi
kill "$FB_PID" 2>/dev/null
rm -f "$FB_PID_FILE" "$MD7"

# --- Test: hook warns and exits 2 when neither stdin nor env carries a session id ---
# Silent no-op was the original leak's failure shape; the hook must say so.
MD8=$(mktemp --suffix=.md); echo "# g" > "$MD8"
CLAUDE_CODE_SESSION_ID=no-id-session "$SERVE" "$MD8" >/dev/null
NI_PID_FILE="$XDG_CACHE_HOME/claude-grip/no-id-session.pid"
NI_PID=$(awk '{print $1}' "$NI_PID_FILE")

NI_ERR=$(echo '{not json' | env -u CLAUDE_CODE_SESSION_ID "$HOOK" 2>&1 >/dev/null)
NI_RC=$?
sleep 0.2
if [ "$NI_RC" -eq 2 ] && [ -n "$NI_ERR" ] && kill -0 "$NI_PID" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: missing session id warns on stderr, exits 2"
else
  FAIL=$((FAIL+1)); echo "  FAIL: missing session id path (rc=$NI_RC err='$NI_ERR')"
fi
kill "$NI_PID" 2>/dev/null
rm -f "$NI_PID_FILE" "$XDG_CACHE_HOME/claude-grip/no-id-session.log" "$MD8"

# --- Test: hook with mismatched starttime does NOT kill unrelated process ---
sleep 60 &
HOOK_VICTIM=$!
HOOK_VICT_FILE="$XDG_CACHE_HOME/claude-grip/hook-victim.pid"
echo "$HOOK_VICTIM 1" > "$HOOK_VICT_FILE"

echo '{"session_id":"hook-victim"}' | env -u CLAUDE_CODE_SESSION_ID "$HOOK"

if kill -0 "$HOOK_VICTIM" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: hook skipped kill on stale starttime"
else
  FAIL=$((FAIL+1)); echo "  FAIL: hook killed victim on stale starttime"
fi
# The pid file must actually have been located via stdin JSON and consumed —
# otherwise a stdin-parse failure would pass this test as a silent no-op.
if [ ! -f "$HOOK_VICT_FILE" ]; then
  PASS=$((PASS+1)); echo "  PASS: hook consumed stale-starttime PID file"
else
  FAIL=$((FAIL+1)); echo "  FAIL: hook did not read/consume stale-starttime PID file"
fi

kill "$HOOK_VICTIM" 2>/dev/null
rm -f "$HOOK_VICT_FILE"

# --- Test: without GRIP_GATE_DOMAIN the URL is the grip's own host:port ---
MD6=$(mktemp --suffix=.md); echo "# e" > "$MD6"
URL_PLAIN=$(CLAUDE_CODE_SESSION_ID=plain-url GRIP_GATE_DOMAIN= "$SERVE" "$MD6")
assert_contains "no gate domain -> grip's own http URL" "$URL_PLAIN" "http://<lan-ip>:"
PLAIN_PID_FILE="$XDG_CACHE_HOME/claude-grip/plain-url.pid"
[ -f "$PLAIN_PID_FILE" ] && kill "$(awk '{print $1}' "$PLAIN_PID_FILE")" 2>/dev/null
rm -f "$PLAIN_PID_FILE" "$MD6"

# --- Test: GRIP_OWNER_PID override records the owner as fields 6-7 ---
sleep 300 &
OWNER=$!
KILL_LIST="$KILL_LIST $OWNER"
OWNER_START=$(awk '{sub(/\([^)]*\) /, ""); print $21}' "/proc/$OWNER/stat")

MD_O=$(mktemp --suffix=.md); echo "# o" > "$MD_O"
URL_O=$(GRIP_OWNER_PID="$OWNER" GRIP_OWNER_START="$OWNER_START" CLAUDE_CODE_SESSION_ID=owner-override "$SERVE" "$MD_O")
assert_contains "owner override serve printed a URL" "$URL_O" "https://p"

O_PID_FILE="$XDG_CACHE_HOME/claude-grip/owner-override.pid"
assert_eq "owner override pid file has one line" "$(grep -c . "$O_PID_FILE")" "1"
assert_eq "owner override record has 7 tab-fields" "$(awk -F'\t' '{print NF}' "$O_PID_FILE")" "7"
assert_eq "owner PID recorded in field 6" "$(awk -F'\t' '{print $6}' "$O_PID_FILE")" "$OWNER"
assert_eq "owner starttime recorded in field 7" "$(awk -F'\t' '{print $7}' "$O_PID_FILE")" "$OWNER_START"

O_GRIP=$(awk '{print $1}' "$O_PID_FILE")
kill "$O_GRIP" "$OWNER" 2>/dev/null
rm -f "$O_PID_FILE" "$XDG_CACHE_HOME/claude-grip/owner-override.log" "$MD_O"

# --- Test: set-but-empty GRIP_OWNER_PID records no owner (regression guard) ---
MD_E=$(mktemp --suffix=.md); echo "# e" > "$MD_E"
URL_E=$(GRIP_OWNER_PID= CLAUDE_CODE_SESSION_ID=owner-empty "$SERVE" "$MD_E")
assert_contains "empty-owner serve printed a URL" "$URL_E" "https://p"

E_PID_FILE="$XDG_CACHE_HOME/claude-grip/owner-empty.pid"
assert_eq "empty-owner record has 5 tab-fields" "$(awk -F'\t' '{print NF}' "$E_PID_FILE")" "5"

E_GRIP=$(awk '{print $1}' "$E_PID_FILE")
kill "$E_GRIP" 2>/dev/null
rm -f "$E_PID_FILE" "$XDG_CACHE_HOME/claude-grip/owner-empty.log" "$MD_E"

# --- Test: the owner walk records the nearest claude/versions ancestor ---
# The walk starts at serve.sh's parent and climbs by ppid. exec -a rewrites
# argv[0] (cmdline) of a bash running this helper script, placing a fake
# "claude/versions" process CLOSER to serve.sh than any real CLI ancestor, so
# the walk's find is deterministic wherever the suite runs. The helper records
# its own PID ($$ — it runs in the faked process), redirects the URL to a file
# so the background job is not held open, and stays alive until killed so the
# harness can inspect /proc without a race.
WALK_SERVE="$FAKE_BIN/walk-calls-serve.sh"
cat > "$WALK_SERVE" <<'EOF'
echo "$$" > "$3"
"$1" "$2" > "$4"
sleep 5
EOF

MD_W=$(mktemp --suffix=.md); echo "# w" > "$MD_W"
W_URL_FILE="$FAKE_BIN/walk-url.txt"
env -u GRIP_OWNER_PID -u GRIP_OWNER_START CLAUDE_CODE_SESSION_ID=owner-walk \
  bash -c 'exec -a /tmp/fake/claude/versions/owner-test bash "$1" "$2" "$3" "$4" "$5"' \
  _ "$WALK_SERVE" "$SERVE" "$MD_W" "$FAKE_BIN/walk-ancestor.pid" "$W_URL_FILE" &
KILL_LIST="$KILL_LIST $!"
await_file "$FAKE_BIN/walk-ancestor.pid"
W_ANCESTOR=$(cat "$FAKE_BIN/walk-ancestor.pid")
await_file "$XDG_CACHE_HOME/claude-grip/owner-walk.pid"

assert_contains "walk serve printed a URL" "$(cat "$W_URL_FILE")" "https://p"
W_PID_FILE="$XDG_CACHE_HOME/claude-grip/owner-walk.pid"
assert_eq "walk record has 7 tab-fields" "$(awk -F'\t' '{print NF}' "$W_PID_FILE")" "7"
assert_eq "walk owner is the argv0-faked ancestor" "$(awk -F'\t' '{print $6}' "$W_PID_FILE")" "$W_ANCESTOR"
assert_eq "walk owner starttime matches /proc" \
  "$(awk -F'\t' '{print $7}' "$W_PID_FILE")" \
  "$(awk '{sub(/\([^)]*\) /, ""); print $21}' "/proc/$W_ANCESTOR/stat")"
assert_contains "walk matched the faked claude argv0" \
  "$(tr '\0' ' ' < "/proc/$W_ANCESTOR/cmdline")" "claude/versions/owner-test"

W_GRIP=$(awk '{print $1}' "$W_PID_FILE")
kill "$W_GRIP" "$W_ANCESTOR" 2>/dev/null
wait "$W_ANCESTOR" 2>/dev/null
rm -f "$W_PID_FILE" "$XDG_CACHE_HOME/claude-grip/owner-walk.log" "$MD_W" \
  "$FAKE_BIN/walk-ancestor.pid" "$W_URL_FILE"

# Companion negative: a plain argv[0] ancestor must never be recorded as the
# owner. With the walk active the nearest match may still be a REAL claude/
# versions CLI (the suite itself often runs inside one), so the deterministic
# invariant is conditional: either no owner was recorded, or the recorded
# owner is a genuine claude/versions process — never the plain-argv0 one.
MD_N=$(mktemp --suffix=.md); echo "# n" > "$MD_N"
N_URL_FILE="$FAKE_BIN/walk-plain-url.txt"
env -u GRIP_OWNER_PID -u GRIP_OWNER_START CLAUDE_CODE_SESSION_ID=owner-walk-plain \
  bash -c 'exec -a /tmp/plain-not-claude bash "$1" "$2" "$3" "$4" "$5"' \
  _ "$WALK_SERVE" "$SERVE" "$MD_N" "$FAKE_BIN/walk-plain.pid" "$N_URL_FILE" &
KILL_LIST="$KILL_LIST $!"
await_file "$FAKE_BIN/walk-plain.pid"
N_ANCESTOR=$(cat "$FAKE_BIN/walk-plain.pid")
await_file "$XDG_CACHE_HOME/claude-grip/owner-walk-plain.pid"

N_PID_FILE="$XDG_CACHE_HOME/claude-grip/owner-walk-plain.pid"
N_FIELDS=$(awk -F'\t' '{print NF}' "$N_PID_FILE")
N_OPID=$(awk -F'\t' '{print $6}' "$N_PID_FILE")
if [ "$N_FIELDS" = "5" ]; then
  PASS=$((PASS+1)); echo "  PASS: plain argv0 walk found no owner (5 tab-fields)"
elif [ "$N_FIELDS" = "7" ]; then
  if [ "$N_OPID" != "$N_ANCESTOR" ] \
     && tr '\0' ' ' < "/proc/$N_OPID/cmdline" | grep -qF "claude/versions/"; then
    PASS=$((PASS+1)); echo "  PASS: plain argv0 skipped; real claude/versions ancestor recorded"
  else
    FAIL=$((FAIL+1)); echo "  FAIL: plain argv0 recorded as owner (pid $N_OPID)"
  fi
else
  FAIL=$((FAIL+1)); echo "  FAIL: plain argv0 record has $N_FIELDS tab-fields (want 5 or 7)"
fi

N_GRIP=$(awk '{print $1}' "$N_PID_FILE")
kill "$N_GRIP" "$N_ANCESTOR" 2>/dev/null
wait "$N_ANCESTOR" 2>/dev/null
rm -f "$N_PID_FILE" "$XDG_CACHE_HOME/claude-grip/owner-walk-plain.log" "$MD_N" \
  "$FAKE_BIN/walk-plain.pid" "$N_URL_FILE"

# --- Orphan sweep: a serve run reaps other sessions' dead-owner grips ---
# Every test here proves a GLOBAL behavior: the fixture lives in a SECOND
# session's pid file (a real serve with an explicit GRIP_OWNER_PID override —
# the harness exports GRIP_OWNER_PID="" — or a hand-written record), and the
# sweep is triggered by a serve in a distinct runner session, which must judge
# the other session's file per the owner-liveness truth table without ever
# signaling an owner or a recycled grip PID.

# Ground-truth starttime via the independent paren regex (keeps the leading
# PID, so starttime is token 21) — the convention the owner tests use.
sweep_owner_start() {
  awk '{sub(/\([^)]*\) /, ""); print $21}' "/proc/$1/stat"
}

# --- Test: sweep reaps a grip whose owning session died (red-first) ---
sleep 300 & SW_OWNER1=$!
KILL_LIST="$KILL_LIST $SW_OWNER1"
MD_S1=$(mktemp --suffix=.md); echo "# s1" > "$MD_S1"
MD_A1=$(mktemp --suffix=.md); echo "# a1" > "$MD_A1"

GRIP_OWNER_PID="$SW_OWNER1" GRIP_OWNER_START="$(sweep_owner_start "$SW_OWNER1")" \
  CLAUDE_CODE_SESSION_ID=sweep-b1 "$SERVE" "$MD_S1" >/dev/null
SW_B1_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-b1.pid"
SW_B1_LOG="$XDG_CACHE_HOME/claude-grip/sweep-b1.log"
SW_B1_GRIP=$(awk '{print $1}' "$SW_B1_PID_FILE")
KILL_LIST="$KILL_LIST $SW_B1_GRIP"

kill "$SW_OWNER1"
sleep 0.2
CLAUDE_CODE_SESSION_ID=sweep-a1 "$SERVE" "$MD_A1" >/dev/null
SW_A1_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-a1.pid"
SW_A1_GRIP=$(awk '{print $1}' "$SW_A1_PID_FILE")
sleep 0.2

if kill -0 "$SW_B1_GRIP" 2>/dev/null; then
  FAIL=$((FAIL+1)); echo "  FAIL: sweep left the dead-owner orphan alive ($SW_B1_GRIP)"
else
  PASS=$((PASS+1)); echo "  PASS: sweep killed the dead-owner orphan"
fi
if [ -f "$SW_B1_PID_FILE" ] || [ -f "$SW_B1_LOG" ]; then
  FAIL=$((FAIL+1)); echo "  FAIL: sweep did not remove the emptied pid file and log"
else
  PASS=$((PASS+1)); echo "  PASS: sweep removed the emptied pid file and log"
fi

kill "$SW_A1_GRIP" "$SW_B1_GRIP" 2>/dev/null
rm -f "$SW_A1_PID_FILE" "$XDG_CACHE_HOME/claude-grip/sweep-a1.log" \
  "$SW_B1_PID_FILE" "$SW_B1_LOG" "$MD_S1" "$MD_A1"

# --- Test: sweep keeps a grip whose owner is alive (regression guard) ---
sleep 300 & SW_OWNER2=$!
KILL_LIST="$KILL_LIST $SW_OWNER2"
MD_S2=$(mktemp --suffix=.md); echo "# s2" > "$MD_S2"
MD_A2=$(mktemp --suffix=.md); echo "# a2" > "$MD_A2"

GRIP_OWNER_PID="$SW_OWNER2" GRIP_OWNER_START="$(sweep_owner_start "$SW_OWNER2")" \
  CLAUDE_CODE_SESSION_ID=sweep-b2 "$SERVE" "$MD_S2" >/dev/null
SW_B2_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-b2.pid"
SW_B2_LOG="$XDG_CACHE_HOME/claude-grip/sweep-b2.log"
SW_B2_LINE=$(cat "$SW_B2_PID_FILE")
SW_B2_GRIP=$(awk '{print $1}' "$SW_B2_PID_FILE")
KILL_LIST="$KILL_LIST $SW_B2_GRIP"

CLAUDE_CODE_SESSION_ID=sweep-a2 "$SERVE" "$MD_A2" >/dev/null
SW_A2_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-a2.pid"
SW_A2_GRIP=$(awk '{print $1}' "$SW_A2_PID_FILE")
sleep 0.2

if kill -0 "$SW_B2_GRIP" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: sweep left the live-owner grip alive"
else
  FAIL=$((FAIL+1)); echo "  FAIL: sweep killed a grip whose owner is alive ($SW_B2_GRIP)"
fi
assert_eq "sweep left the live-owner pid file byte-identical" "$(cat "$SW_B2_PID_FILE")" "$SW_B2_LINE"
assert_eq "surviving line keeps 7 tab-fields" "$(awk -F'\t' '{print NF}' "$SW_B2_PID_FILE")" "7"
assert_eq "surviving line keeps owner PID in field 6" "$(awk -F'\t' '{print $6}' "$SW_B2_PID_FILE")" "$SW_OWNER2"
assert_eq "surviving line keeps owner starttime in field 7" \
  "$(awk -F'\t' '{print $7}' "$SW_B2_PID_FILE")" "$(sweep_owner_start "$SW_OWNER2")"
if [ -f "$SW_B2_LOG" ]; then
  PASS=$((PASS+1)); echo "  PASS: sweep left the live-owner log in place"
else
  FAIL=$((FAIL+1)); echo "  FAIL: sweep removed a live session's log"
fi

kill "$SW_A2_GRIP" "$SW_B2_GRIP" "$SW_OWNER2" 2>/dev/null
rm -f "$SW_A2_PID_FILE" "$XDG_CACHE_HOME/claude-grip/sweep-a2.log" \
  "$SW_B2_PID_FILE" "$SW_B2_LOG" "$MD_S2" "$MD_A2"

# --- Test: sweep reaps on a recycled owner PID and never signals the squatter (red-first) ---
sleep 60 & SW_SQ3=$!
KILL_LIST="$KILL_LIST $SW_SQ3"
MD_S3=$(mktemp --suffix=.md); echo "# s3" > "$MD_S3"
MD_A3=$(mktemp --suffix=.md); echo "# a3" > "$MD_A3"

# The recorded owner starttime is the squatter's +1: same PID slot, different
# process — the truth table's "owner dead/recycled" branch.
GRIP_OWNER_PID="$SW_SQ3" GRIP_OWNER_START="$(( $(sweep_owner_start "$SW_SQ3") + 1 ))" \
  CLAUDE_CODE_SESSION_ID=sweep-b3 "$SERVE" "$MD_S3" >/dev/null
SW_B3_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-b3.pid"
SW_B3_LOG="$XDG_CACHE_HOME/claude-grip/sweep-b3.log"
SW_B3_GRIP=$(awk '{print $1}' "$SW_B3_PID_FILE")
KILL_LIST="$KILL_LIST $SW_B3_GRIP"

CLAUDE_CODE_SESSION_ID=sweep-a3 "$SERVE" "$MD_A3" >/dev/null
SW_A3_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-a3.pid"
SW_A3_GRIP=$(awk '{print $1}' "$SW_A3_PID_FILE")
sleep 0.2

if kill -0 "$SW_B3_GRIP" 2>/dev/null; then
  FAIL=$((FAIL+1)); echo "  FAIL: sweep did not reap the recycled-owner grip ($SW_B3_GRIP)"
else
  PASS=$((PASS+1)); echo "  PASS: sweep reaped the recycled-owner grip"
fi
if kill -0 "$SW_SQ3" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: recycled-owner squatter survived (owner never signaled)"
else
  FAIL=$((FAIL+1)); echo "  FAIL: squatter in the owner PID slot was killed ($SW_SQ3)"
fi
if [ -f "$SW_B3_PID_FILE" ] || [ -f "$SW_B3_LOG" ]; then
  FAIL=$((FAIL+1)); echo "  FAIL: sweep did not remove the recycled-owner pid file and log"
else
  PASS=$((PASS+1)); echo "  PASS: sweep removed the recycled-owner pid file and log"
fi

kill "$SW_A3_GRIP" "$SW_SQ3" "$SW_B3_GRIP" 2>/dev/null
rm -f "$SW_A3_PID_FILE" "$XDG_CACHE_HOME/claude-grip/sweep-a3.log" \
  "$SW_B3_PID_FILE" "$SW_B3_LOG" "$MD_S3" "$MD_A3"

# --- Test: sweep prunes a recycled grip PID in another session, squatter survives (red-first) ---
sleep 60 & SW_SQ4=$!
KILL_LIST="$KILL_LIST $SW_SQ4"
MD_A4=$(mktemp --suffix=.md); echo "# a4" > "$MD_A4"
SW_C4_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-c4.pid"
SW_C4_LOG="$XDG_CACHE_HOME/claude-grip/sweep-c4.log"
# Hand-written stale record: the grip slot holds a live, unrelated sleeper
# with a wrong starttime, and the owner pair is numeric but long-dead. The
# grip check fires before any owner logic, so the squatter must never be
# signaled even though the dangerous kill branch is reached.
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
  "$SW_SQ4" "1" "<lan-ip>" "6904" "/tmp/sweep-c4" "999999" "999999" > "$SW_C4_PID_FILE"
echo "orphan log" > "$SW_C4_LOG"

CLAUDE_CODE_SESSION_ID=sweep-a4 "$SERVE" "$MD_A4" >/dev/null
SW_A4_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-a4.pid"
SW_A4_GRIP=$(awk '{print $1}' "$SW_A4_PID_FILE")
sleep 0.2

if kill -0 "$SW_SQ4" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: recycled grip-PID squatter survived"
else
  FAIL=$((FAIL+1)); echo "  FAIL: sweep signaled the recycled grip PID's squatter ($SW_SQ4)"
fi
if [ -f "$SW_C4_PID_FILE" ] || [ -f "$SW_C4_LOG" ]; then
  FAIL=$((FAIL+1)); echo "  FAIL: sweep did not prune the all-dead pid file and log"
else
  PASS=$((PASS+1)); echo "  PASS: sweep pruned the all-dead pid file and log"
fi

kill "$SW_A4_GRIP" "$SW_SQ4" 2>/dev/null
rm -f "$SW_A4_PID_FILE" "$XDG_CACHE_HOME/claude-grip/sweep-a4.log" \
  "$SW_C4_PID_FILE" "$SW_C4_LOG" "$MD_A4"

# --- Test: sweep leaves a legacy spaced-ROOT line alone (regression guard) ---
SW_D5_DIR=$(mktemp -d)
echo "# d5" > "$SW_D5_DIR/doc.md"
SW_D5_LOG="$XDG_CACHE_HOME/claude-grip/sweep-d5.log"
"$FAKE_BIN/grip" -p 6905 "$SW_D5_DIR/doc.md" > "$SW_D5_LOG" 2>&1 &
SW_D5_GRIP=$!
KILL_LIST="$KILL_LIST $SW_D5_GRIP"
sleep 0.2
SW_D5_ST=$(sweep_owner_start "$SW_D5_GRIP")
SW_D5_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-d5.pid"
# Legacy 5-field space-separated record whose ROOT contains a space; the
# owner is unknown by definition, so the sweep must keep it untouched.
printf '%s %s %s %s %s\n' \
  "$SW_D5_GRIP" "$SW_D5_ST" "<lan-ip>" "6905" "$SW_D5_DIR/root with space" > "$SW_D5_PID_FILE"
SW_D5_BEFORE=$(cat "$SW_D5_PID_FILE")

MD_A5=$(mktemp --suffix=.md); echo "# a5" > "$MD_A5"
CLAUDE_CODE_SESSION_ID=sweep-a5 "$SERVE" "$MD_A5" >/dev/null
SW_A5_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-a5.pid"
SW_A5_GRIP=$(awk '{print $1}' "$SW_A5_PID_FILE")
sleep 0.2

if kill -0 "$SW_D5_GRIP" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: legacy-record grip survived the sweep"
else
  FAIL=$((FAIL+1)); echo "  FAIL: sweep killed a legacy-record grip ($SW_D5_GRIP)"
fi
assert_eq "sweep left the legacy spaced-ROOT record untouched" \
  "$(cat "$SW_D5_PID_FILE")" "$SW_D5_BEFORE"

kill "$SW_A5_GRIP" "$SW_D5_GRIP" 2>/dev/null
rm -rf "$SW_D5_DIR"
rm -f "$SW_A5_PID_FILE" "$XDG_CACHE_HOME/claude-grip/sweep-a5.log" \
  "$SW_D5_PID_FILE" "$SW_D5_LOG" "$MD_A5"

# --- Test: sweep kills only the dead-owner line and leaves the partial file untouched (red-first) ---
sleep 300 & SW_OWNER6A=$!
sleep 300 & SW_OWNER6B=$!
KILL_LIST="$KILL_LIST $SW_OWNER6A $SW_OWNER6B"
SW_E6_DIR_A=$(mktemp -d); SW_E6_DIR_B=$(mktemp -d)
echo "# e6a" > "$SW_E6_DIR_A/a.md"; echo "# e6b" > "$SW_E6_DIR_B/b.md"
GRIP_OWNER_PID="$SW_OWNER6A" GRIP_OWNER_START="$(sweep_owner_start "$SW_OWNER6A")" \
  CLAUDE_CODE_SESSION_ID=sweep-e6 "$SERVE" "$SW_E6_DIR_A/a.md" >/dev/null
GRIP_OWNER_PID="$SW_OWNER6B" GRIP_OWNER_START="$(sweep_owner_start "$SW_OWNER6B")" \
  CLAUDE_CODE_SESSION_ID=sweep-e6 "$SERVE" "$SW_E6_DIR_B/b.md" >/dev/null
SW_E6_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-e6.pid"
SW_E6_LOG="$XDG_CACHE_HOME/claude-grip/sweep-e6.log"
SW_E6_GRIP1=$(awk 'NR==1{print $1}' "$SW_E6_PID_FILE")
SW_E6_GRIP2=$(awk 'NR==2{print $1}' "$SW_E6_PID_FILE")
KILL_LIST="$KILL_LIST $SW_E6_GRIP1 $SW_E6_GRIP2"
SW_E6_BEFORE=$(cat "$SW_E6_PID_FILE")

kill "$SW_OWNER6A"
sleep 0.2
MD_A6=$(mktemp --suffix=.md); echo "# a6" > "$MD_A6"
CLAUDE_CODE_SESSION_ID=sweep-a6 "$SERVE" "$MD_A6" >/dev/null
SW_A6_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-a6.pid"
SW_A6_GRIP=$(awk '{print $1}' "$SW_A6_PID_FILE")
sleep 0.2

if kill -0 "$SW_E6_GRIP1" 2>/dev/null; then
  FAIL=$((FAIL+1)); echo "  FAIL: sweep did not kill the partial file's dead-owner grip ($SW_E6_GRIP1)"
else
  PASS=$((PASS+1)); echo "  PASS: sweep killed the partial file's dead-owner grip"
fi
if kill -0 "$SW_E6_GRIP2" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: sweep left the partial file's live-owner grip alive"
else
  FAIL=$((FAIL+1)); echo "  FAIL: sweep killed the partial file's live grip ($SW_E6_GRIP2)"
fi
assert_eq "sweep left the partial file with both lines, dead line unpruned" \
  "$(cat "$SW_E6_PID_FILE")" "$SW_E6_BEFORE"
if [ -f "$SW_E6_LOG" ]; then
  PASS=$((PASS+1)); echo "  PASS: sweep left the partial session's log in place"
else
  FAIL=$((FAIL+1)); echo "  FAIL: sweep removed a surviving session's log"
fi

kill "$SW_A6_GRIP" "$SW_E6_GRIP2" "$SW_OWNER6B" "$SW_E6_GRIP1" 2>/dev/null
rm -rf "$SW_E6_DIR_A" "$SW_E6_DIR_B"
rm -f "$SW_A6_PID_FILE" "$XDG_CACHE_HOME/claude-grip/sweep-a6.log" \
  "$SW_E6_PID_FILE" "$SW_E6_LOG" "$MD_A6"

# --- Test: sweep never touches an already-empty pid file and its log (regression guard) ---
SW_F7_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-f7.pid"
SW_F7_LOG="$XDG_CACHE_HOME/claude-grip/sweep-f7.log"
: > "$SW_F7_PID_FILE"
echo "in-flight spawn log" > "$SW_F7_LOG"

MD_A7=$(mktemp --suffix=.md); echo "# a7" > "$MD_A7"
CLAUDE_CODE_SESSION_ID=sweep-a7 "$SERVE" "$MD_A7" >/dev/null
SW_A7_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-a7.pid"
SW_A7_GRIP=$(awk '{print $1}' "$SW_A7_PID_FILE")

if [ -f "$SW_F7_PID_FILE" ] && [ ! -s "$SW_F7_PID_FILE" ]; then
  PASS=$((PASS+1)); echo "  PASS: sweep left the empty (in-flight) pid file alone"
else
  FAIL=$((FAIL+1)); echo "  FAIL: sweep removed or wrote the in-flight pid file"
fi
assert_eq "sweep left the in-flight log untouched" "$(cat "$SW_F7_LOG")" "in-flight spawn log"

kill "$SW_A7_GRIP" 2>/dev/null
rm -f "$SW_A7_PID_FILE" "$XDG_CACHE_HOME/claude-grip/sweep-a7.log" \
  "$SW_F7_PID_FILE" "$SW_F7_LOG" "$MD_A7"

# --- Test: a grip that survives the signal keeps its record (red-first) ---
# Fixture: a fake grip that LOGS the delivered TERM and keeps running. The
# signal log proves the sweep attempted the kill (a no-sweep run cannot pass
# this test); the kept line plus the live grip pin the post-signal
# confirmation rule: a surviving grip is never pruned by the sweep that
# signaled it — the next sweep retries.
cat > "$FAKE_BIN/stubborn-grip" <<'EOF'
#!/bin/bash
# Fake grip whose TERM trap records the signal and keeps running, standing in
# for a grip the sweep cannot terminate.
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
echo "Serving on http://<lan-ip>:$PORT/$(basename "$FILE")"
trap 'printf TERM >> "$FAKE_GRIP_SIGNAL_LOG"' TERM
sleep 3600 &
CHILD=$!
# wait returns each time the trapped TERM interrupts it; loop until the
# child really exits so the grip process survives signals indefinitely.
while kill -0 "$CHILD" 2>/dev/null; do
  wait "$CHILD"
done
EOF
chmod +x "$FAKE_BIN/stubborn-grip"

sleep 300 & SW_OWNER8=$!
KILL_LIST="$KILL_LIST $SW_OWNER8"
MD_S8=$(mktemp --suffix=.md); echo "# s8" > "$MD_S8"
MD_A8=$(mktemp --suffix=.md); echo "# a8" > "$MD_A8"
SW_H8_SIGNALS="$FAKE_BIN/sweep-h8-signals"
: > "$SW_H8_SIGNALS"

GRIP_BIN="$FAKE_BIN/stubborn-grip" FAKE_GRIP_SIGNAL_LOG="$SW_H8_SIGNALS" \
  GRIP_OWNER_PID="$SW_OWNER8" GRIP_OWNER_START="$(sweep_owner_start "$SW_OWNER8")" \
  CLAUDE_CODE_SESSION_ID=sweep-h8 "$SERVE" "$MD_S8" >/dev/null
SW_H8_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-h8.pid"
SW_H8_LOG="$XDG_CACHE_HOME/claude-grip/sweep-h8.log"
SW_H8_LINE=$(cat "$SW_H8_PID_FILE")
SW_H8_GRIP=$(awk '{print $1}' "$SW_H8_PID_FILE")

kill "$SW_OWNER8"
sleep 0.2
CLAUDE_CODE_SESSION_ID=sweep-a8 "$SERVE" "$MD_A8" >/dev/null
SW_A8_PID_FILE="$XDG_CACHE_HOME/claude-grip/sweep-a8.pid"
SW_A8_GRIP=$(awk '{print $1}' "$SW_A8_PID_FILE")
sleep 0.2

assert_contains "sweep delivered TERM to the stubborn grip" "$(cat "$SW_H8_SIGNALS")" "TERM"
if kill -0 "$SW_H8_GRIP" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: stubborn grip survived the signal"
else
  FAIL=$((FAIL+1)); echo "  FAIL: stubborn grip did not survive ($SW_H8_GRIP)"
fi
assert_eq "survivor kept its pid-file line" "$(cat "$SW_H8_PID_FILE")" "$SW_H8_LINE"
if [ -f "$SW_H8_LOG" ]; then
  PASS=$((PASS+1)); echo "  PASS: survivor's log untouched"
else
  FAIL=$((FAIL+1)); echo "  FAIL: sweep removed a surviving grip's log"
fi

pkill -9 -P "$SW_H8_GRIP" 2>/dev/null || true
kill -9 "$SW_H8_GRIP" 2>/dev/null
kill "$SW_A8_GRIP" 2>/dev/null
rm -f "$SW_A8_PID_FILE" "$XDG_CACHE_HOME/claude-grip/sweep-a8.log" \
  "$SW_H8_PID_FILE" "$SW_H8_LOG" "$MD_S8" "$MD_A8"

# --- Test: reuse re-stamps an orphaned line with the current owner (red-first) ---
# A CLI that died without SessionEnd leaves its owner pair stale in the pid
# file; resuming the same session id reuses the live grip, and the kept line
# must then carry the CURRENT owner — otherwise another session's sweep reads
# the stale pair, judges the grip orphaned, and kills it mid-review. A line
# whose recorded owner is complete and alive keeps its own pair; unknown and
# dead-owner lines are adopted.
sleep 300 & RS_OWNER=$!
KILL_LIST="$KILL_LIST $RS_OWNER"
RS_DIR=$(mktemp -d)
echo "# reuse" > "$RS_DIR/doc.md"
"$FAKE_BIN/grip" -p 6906 "$RS_DIR/doc.md" > "$XDG_CACHE_HOME/claude-grip/reuse-stamp.log" 2>&1 &
RS_GRIP=$!
KILL_LIST="$KILL_LIST $RS_GRIP"
sleep 0.2
RS_PID_FILE="$XDG_CACHE_HOME/claude-grip/reuse-stamp.pid"
# Hand-written live-grip line carrying a dead owner pair: the stale-record
# shape a crash-without-SessionEnd leaves behind for a resumed session.
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
  "$RS_GRIP" "$(sweep_owner_start "$RS_GRIP")" "<lan-ip>" "6906" "$RS_DIR" "999999" "999999" > "$RS_PID_FILE"

URL_RS=$(GRIP_OWNER_PID="$RS_OWNER" GRIP_OWNER_START="$(sweep_owner_start "$RS_OWNER")" \
  CLAUDE_CODE_SESSION_ID=reuse-stamp "$SERVE" "$RS_DIR/doc.md")
assert_contains "stale-owner line still reuses the grip" "$URL_RS" "https://p6906.gate.example.test/doc.md"
assert_eq "reused line re-stamped with the live owner PID" "$(awk -F'\t' '{print $6}' "$RS_PID_FILE")" "$RS_OWNER"
assert_eq "reused line re-stamped with the live owner starttime" \
  "$(awk -F'\t' '{print $7}' "$RS_PID_FILE")" "$(sweep_owner_start "$RS_OWNER")"

# End-to-end: after the re-stamp, another session's sweep must judge the grip
# alive (its owner pair now points at a live process) and leave it serving.
MD_RS=$(mktemp --suffix=.md); echo "# rs-a" > "$MD_RS"
CLAUDE_CODE_SESSION_ID=reuse-stamp-a "$SERVE" "$MD_RS" >/dev/null
RS_A_PID_FILE="$XDG_CACHE_HOME/claude-grip/reuse-stamp-a.pid"
RS_A_GRIP=$(awk '{print $1}' "$RS_A_PID_FILE")
sleep 0.2
if kill -0 "$RS_GRIP" 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: re-stamped grip survives another session's sweep"
else
  FAIL=$((FAIL+1)); echo "  FAIL: sweep killed the re-stamped grip ($RS_GRIP)"
fi
if [ -f "$RS_PID_FILE" ]; then
  PASS=$((PASS+1)); echo "  PASS: re-stamped pid file survives the sweep"
else
  FAIL=$((FAIL+1)); echo "  FAIL: sweep removed the re-stamped session's pid file"
fi

kill "$RS_A_GRIP" "$RS_GRIP" "$RS_OWNER" 2>/dev/null
sleep 0.2
rm -rf "$RS_DIR"
rm -f "$RS_A_PID_FILE" "$XDG_CACHE_HOME/claude-grip/reuse-stamp-a.log" \
  "$RS_PID_FILE" "$XDG_CACHE_HOME/claude-grip/reuse-stamp.log" "$MD_RS"

# --- Test: reuse adopts a legacy line when the owner is known ---
# Legacy 5-field space-separated records carry no owner; with a live owner
# resolved, the reuse loop adopts them into the tab format with the current
# owner pair. The spaced ROOT must survive both the legacy parse and the
# upgrade into tab field 5.
sleep 300 & RL_OWNER=$!
KILL_LIST="$KILL_LIST $RL_OWNER"
RL_BASE=$(mktemp -d)
RL_DIR="$RL_BASE/root with space"
mkdir -p "$RL_DIR"
echo "# legacy" > "$RL_DIR/old.md"
"$FAKE_BIN/grip" -p 6907 "$RL_DIR/old.md" > "$XDG_CACHE_HOME/claude-grip/reuse-legacy.log" 2>&1 &
RL_GRIP=$!
KILL_LIST="$KILL_LIST $RL_GRIP"
sleep 0.2
RL_PID_FILE="$XDG_CACHE_HOME/claude-grip/reuse-legacy.pid"
printf '%s %s %s %s %s\n' \
  "$RL_GRIP" "$(sweep_owner_start "$RL_GRIP")" "<lan-ip>" "6907" "$RL_DIR" > "$RL_PID_FILE"

RL_URL=$(GRIP_OWNER_PID="$RL_OWNER" GRIP_OWNER_START="$(sweep_owner_start "$RL_OWNER")" \
  CLAUDE_CODE_SESSION_ID=reuse-legacy "$SERVE" "$RL_DIR/old.md")
assert_contains "legacy line still reuses the grip" "$RL_URL" "https://p6907.gate.example.test/old.md"
assert_eq "adopted legacy line upgraded to 7 tab-fields" "$(awk -F'\t' '{print NF}' "$RL_PID_FILE")" "7"
assert_eq "adopted legacy line keeps its spaced ROOT" "$(awk -F'\t' '{print $5}' "$RL_PID_FILE")" "$RL_DIR"
assert_eq "adopted legacy line carries the live owner PID" "$(awk -F'\t' '{print $6}' "$RL_PID_FILE")" "$RL_OWNER"
assert_eq "adopted legacy line carries the live owner starttime" \
  "$(awk -F'\t' '{print $7}' "$RL_PID_FILE")" "$(sweep_owner_start "$RL_OWNER")"

kill "$RL_GRIP" "$RL_OWNER" 2>/dev/null
sleep 0.2
rm -rf "$RL_BASE"
rm -f "$RL_PID_FILE" "$XDG_CACHE_HOME/claude-grip/reuse-legacy.log"

# --- Test: pid-file mutations synchronize on a state-dir lockfile ---
# A deterministic cross-process interleaving (a sweep reads a session's file
# as all-dead while that session's serve rewrites it) cannot be staged
# reliably, so this pins the mechanism instead: every serve creates the
# lockfile, and it is a flock-able regular file that the serve does not hold
# after exiting (mutations hold it only inside their critical sections).
LM_MD=$(mktemp --suffix=.md); echo "# l" > "$LM_MD"
CLAUDE_CODE_SESSION_ID=lockfile "$SERVE" "$LM_MD" >/dev/null
LM_LOCK="$XDG_CACHE_HOME/claude-grip/.lock"
if [ -f "$LM_LOCK" ]; then
  PASS=$((PASS+1)); echo "  PASS: serve created the state-dir lockfile"
else
  FAIL=$((FAIL+1)); echo "  FAIL: no lockfile at $LM_LOCK"
fi
if flock -n "$LM_LOCK" true 2>/dev/null; then
  PASS=$((PASS+1)); echo "  PASS: lockfile is flock-able and free after the serve exits"
else
  FAIL=$((FAIL+1)); echo "  FAIL: lockfile held or not flock-able after serve exit"
fi
LM_PID_FILE="$XDG_CACHE_HOME/claude-grip/lockfile.pid"
LM_GRIP=$(awk '{print $1}' "$LM_PID_FILE")
kill "$LM_GRIP" 2>/dev/null
sleep 0.2
rm -f "$LM_PID_FILE" "$XDG_CACHE_HOME/claude-grip/lockfile.log" "$LM_MD"

# --- Test: escape-currency-dollars.py escapes currency, preserves code and math ---
# go-grip's MathJax extension pairs any two $ in one block as inline math, so
# currency like "$1,200 ... $3,400" italicizes the prose between the amounts and
# swallows **bold**. The skill's serve step must escape every currency $ as \$,
# while leaving code (a backslash there would render literally) and real math
# ($x^2$ — no digit after the opening $) untouched.
ESC="$DOTFILES/.claude/skills/grip-review/escape-currency-dollars.py"

ESC_DIR=$(mktemp -d)
ESC_MD="$ESC_DIR/sample.md"
cat > "$ESC_MD" <<'EOF'
The migration costs $1,200 up front and **$3,400 per month** after that.
A pre-escaped amount \$50 must stay escaped, not double-escaped.
Non-currency $vars and real math $x^2$ must stay untouched.

```bash
export MONTHLY_BUDGET=$3400
```

Run `awk '{sum+=$100}' ledger` to total the ledger.
EOF

ESC_OUT=$("$ESC" "$ESC_MD")
# Exactly two currency $ in prose: $1,200 and $3,400.
assert_contains "escape reports 2 replacements" "$ESC_OUT" "2"

PROSE=$(sed -n '1,3p' "$ESC_MD")
assert_contains "currency $ escaped" "$PROSE" '\$1,200 up front and **\$3,400 per month**'
assert_contains "pre-escaped \$50 not double-escaped" "$PROSE" '\$50'
assert_contains "non-currency \$vars untouched" "$PROSE" '$vars'
assert_contains "real math \$x^2\$ untouched" "$PROSE" '$x^2$'

FENCE=$(sed -n '6p' "$ESC_MD")
assert_contains "code fence \$ untouched" "$FENCE" '$3400'

SPAN=$(sed -n '9p' "$ESC_MD")
assert_contains "inline code \$ untouched" "$SPAN" 'sum+=$100'

# Idempotent: a second pass must change nothing.
ESC_OUT2=$("$ESC" "$ESC_MD")
assert_contains "second pass reports 0 replacements" "$ESC_OUT2" "0"

# Directory arguments NEVER write — a bulk directory rewrite is the footgun
# this design exists to avoid. A directory arg scans read-only and reports
# only the affected files; escaping happens per single file, chosen by
# judgment. --check does the same for a single file argument.
ESC_DIR2=$(mktemp -d)
mkdir -p "$ESC_DIR2/sub" "$ESC_DIR2/.hidden"
printf 'Costs $99 today.\n' > "$ESC_DIR2/with-currency.md"
printf 'No money here.\n' > "$ESC_DIR2/clean.md"
printf 'Owes $7 to $12 in prose.\n' > "$ESC_DIR2/sub/nested.md"
printf 'Hidden $5 note.\n' > "$ESC_DIR2/.hidden/secret.md"
printf 'Binary \xff\xfe here.\n' > "$ESC_DIR2/nonutf8.md"

ESC_DIR_OUT=$("$ESC" "$ESC_DIR2" 2>&1)
assert_contains "dir scan reports affected sibling" "$ESC_DIR_OUT" "with-currency.md: 1 unescaped currency \$"
assert_contains "dir scan reports affected nested" "$ESC_DIR_OUT" "sub/nested.md: 2 unescaped currency \$"
if echo "$ESC_DIR_OUT" | grep -qF "clean.md"; then
  FAIL=$((FAIL+1)); echo "  FAIL: dir scan lists clean file (noise)"
else
  PASS=$((PASS+1)); echo "  PASS: dir scan omits clean file"
fi
if echo "$ESC_DIR_OUT" | grep -qF ".hidden"; then
  FAIL=$((FAIL+1)); echo "  FAIL: dir scan descends into hidden dir"
else
  PASS=$((PASS+1)); echo "  PASS: dir scan skips hidden dirs"
fi
assert_contains "dir scan leaves sibling unmodified" "$(cat "$ESC_DIR2/with-currency.md")" 'Costs $99 today.'
assert_contains "dir scan leaves nested unmodified" "$(cat "$ESC_DIR2/sub/nested.md")" 'Owes $7 to $12 in prose.'
if echo "$ESC_DIR_OUT" | grep -qF "nonutf8.md"; then
  PASS=$((PASS+1)); echo "  PASS: dir scan reports non-UTF-8 file as error"
else
  FAIL=$((FAIL+1)); echo "  FAIL: dir scan swallowed non-UTF-8 file silently"
fi

# Escaping happens per file: the sibling in scope gets escaped, the rest of
# the tree stays as-is.
"$ESC" "$ESC_DIR2/with-currency.md" >/dev/null
assert_contains "per-file escape rewrites sibling" "$(cat "$ESC_DIR2/with-currency.md")" '\$99'
assert_contains "per-file escape leaves nested alone" "$(cat "$ESC_DIR2/sub/nested.md")" 'Owes $7 to $12 in prose.'

# --check on a single file: reports the count, writes nothing.
ESC_CHECK_FILE=$("$ESC" --check "$ESC_DIR2/sub/nested.md")
assert_contains "check on single file reports count" "$ESC_CHECK_FILE" "2 unescaped currency \$"
assert_contains "check left single file unmodified" "$(cat "$ESC_DIR2/sub/nested.md")" 'Owes $7 to $12 in prose.'

# A nonexistent path is an error, not silence.
ESC_MISSING_OUT=$("$ESC" "$ESC_DIR2/nope.md" 2>&1)
ESC_MISSING_RC=$?
if [ "$ESC_MISSING_RC" -ne 0 ] && echo "$ESC_MISSING_OUT" | grep -qF "no such file or directory"; then
  PASS=$((PASS+1)); echo "  PASS: nonexistent path errors with nonzero exit"
else
  FAIL=$((FAIL+1)); echo "  FAIL: nonexistent path rc=$ESC_MISSING_RC out=$ESC_MISSING_OUT"
fi

# A bad arg must not suppress a good arg's scan summary (per-arg error flag).
ESC_MIXED=$("$ESC" "$ESC_DIR2/nope.md" "$ESC_DIR2" 2>&1)
assert_contains "mixed args still summarize the good dir" "$ESC_MIXED" "of 4 markdown files scanned; see errors above"

# Partial summary with exactly one readable file: the noun describes the total
# set, so it must pluralize from the scanned count, not the successful count.
ESC_PART=$(mktemp -d)
printf 'Costs $99 today.\n' > "$ESC_PART/good.md"
printf 'Binary \xff\xfe here.\n' > "$ESC_PART/bad.md"
ESC_PART_OUT=$("$ESC" "$ESC_PART" 2>&1)
assert_contains "partial summary pluralizes from scanned count" "$ESC_PART_OUT" "1 of 2 markdown files scanned"
rm -rf "$ESC_PART"

rm -rf "$ESC_DIR2"

# CRLF files must keep their line endings: reading in default text mode
# translates \r\n to \n, so a rewrite would silently reflow the whole file.
ESC_CRLF=$(mktemp --suffix=.md)
printf 'Costs $99 total.\r\nSecond line.\r\n' > "$ESC_CRLF"
"$ESC" "$ESC_CRLF" >/dev/null
CR_COUNT=$(tr -cd '\r' < "$ESC_CRLF" | wc -c)
assert_eq "CRLF file keeps its carriage returns" "$CR_COUNT" "2"
assert_contains "CRLF file still escaped" "$(cat "$ESC_CRLF")" '\$99'
rm -f "$ESC_CRLF"
rm -rf "$ESC_DIR"

echo
echo "Results: $PASS passed, $FAIL failed"
exit "$FAIL"
