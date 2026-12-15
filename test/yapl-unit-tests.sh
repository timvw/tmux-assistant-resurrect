#!/usr/bin/env bash
# Hermetic unit tests for yapl session detection / extraction.
#
# Needs no yapl binary and no tmux: sources the library functions directly and
# drives them against a fixture workspace ($SANDBOX/work/.yapl/sessions) plus a
# fixed process-start time. Run locally with: bash test/yapl-unit-tests.sh
# (or: just test-yapl)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# --- isolate all side effects into a temp sandbox ---
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT INT TERM
export TMUX_RESURRECT_DIR="$SANDBOX/resurrect"
export TMUX_ASSISTANT_RESURRECT_DIR="$SANDBOX/state"

WORK="$SANDBOX/work"
SESS="$WORK/.yapl/sessions"
mkdir -p "$SESS" "$TMUX_RESURRECT_DIR" "$TMUX_ASSISTANT_RESURRECT_DIR"

# Fixed "process start" epoch seconds; session headers carry created in MILLISECONDS.
FIXED_START=$(date +%s)
SID_NEW="${FIXED_START}000-a1b2c3d4e5f60001"   # created ~1s before start
SID_OLD="${FIXED_START}000-a1b2c3d4e5f60000"   # created ~1h before start

mk_yapl_session() { # file_stem created_ms workspace
	python3 - "$SESS/$1.jsonl" "$2" "$3" "$1" <<'PY'
import json, sys
path, created, workspace, sid = sys.argv[1:5]
with open(path, "w") as f:
    f.write(json.dumps({"type": "header", "id": sid, "model": "m",
                        "workspace": workspace, "created": int(created)}) + "\n")
    f.write(json.dumps({"type": "settings", "model": "m"}) + "\n")
PY
}

mk_yapl_session "$SID_NEW" "$(( (FIXED_START - 1) * 1000 ))" "$WORK"
mk_yapl_session "$SID_OLD" "$(( (FIXED_START - 3600) * 1000 ))" "$WORK"
# Different workspace: must never be selected for $WORK panes.
mk_yapl_session "${FIXED_START}000-a1b2c3d4e5f60002" "$(( FIXED_START * 1000 ))" "/other/place"
# Malformed file: skipped, never propagated.
printf 'not json at all\n{{{ broken\n' >"$SESS/${FIXED_START}000-a1b2c3d4e5f60003.jsonl"
# The newest file (mtime) is the active session; the old one is stale.
touch "$SESS/$SID_NEW.jsonl"
python3 - "$SESS/$SID_OLD.jsonl" "$((FIXED_START - 7200))" <<'PY'
import os, sys
os.utime(sys.argv[1], (int(sys.argv[2]), int(sys.argv[2])))
PY

# Source the libraries (save script has a main() guard, so this only defines
# functions; the top-level mkdir/log lines land in the sandbox via the env
# overrides above).
# shellcheck source=../scripts/lib-detect.sh
source "$REPO_DIR/scripts/lib-detect.sh"
# shellcheck source=../scripts/save-assistant-sessions.sh
source "$REPO_DIR/scripts/save-assistant-sessions.sh" >/dev/null 2>&1

# shellcheck source=lib-assert.sh
source "$REPO_DIR/test/lib-assert.sh"

# Fake PIDs have no /proc start time; pin it so the scorer is deterministic.
get_process_start_epoch() { printf '%s\n' "$FIXED_START"; }

echo "== detect_tool =="
assert_eq "bare yapl"            "yapl" "$(detect_tool 'yapl')"
assert_eq "yapl --resume <id>"   "yapl" "$(detect_tool "yapl --resume $SID_NEW")"
assert_eq "yapl with abs path"   "yapl" "$(detect_tool "$SANDBOX/bin/yapl --model m")"
assert_eq "bash-launched script" "yapl" "$(detect_tool 'bash /opt/bin/yapl --model m')"
assert_eq "no false positive yaplx" "" "$(detect_tool 'yaplx bar')"
assert_eq "unrelated binary"     ""     "$(detect_tool 'vim README.md')"
assert_eq "path arg is not yapl" ""     "$(detect_tool 'vim /tmp/yapl')"

echo "== get_yapl_session: --resume in process args (chicken-and-egg) =="
assert_eq "--resume <id>" "$SID_NEW" "$(get_yapl_session 4242 "yapl --resume $SID_NEW" "$WORK")"
assert_eq "--resume=<id>" "$SID_NEW" "$(get_yapl_session 4242 "yapl --resume=$SID_NEW" "$WORK")"

echo "== get_yapl_session: session-file scan (primary) =="
assert_eq "newest session at/ before process start wins" "$SID_NEW" \
	"$(get_yapl_session 4242 'yapl' "$WORK")"
assert_eq "bare --resume falls through to the scan" "$SID_NEW" \
	"$(get_yapl_session 4242 'yapl --resume' "$WORK")"

mkdir -p "$SANDBOX/empty-work"
assert_eq "unknown cwd finds nothing" "" "$(get_yapl_session 4242 'yapl' "$SANDBOX/empty-work")"
assert_eq "other workspace never leaks in" "" \
	"$(get_yapl_session 4242 'yapl' "/other/place")"

echo "== dedup across panes =="
USED_YAPL_SESSION_IDS=""
register_yapl_session_id "$SID_NEW"
assert_eq "second pane in same cwd gets the older session" "$SID_OLD" \
	"$(get_yapl_session 4243 'yapl' "$WORK")"
# shellcheck disable=SC2034  # global read by the sourced get/register functions
USED_YAPL_SESSION_IDS=""

echo "== YAPL_SESSION_DIR relocation =="
ALT="$SANDBOX/alt-sessions"
mkdir -p "$ALT"
python3 - "$ALT/${FIXED_START}000-b2c3d4e5f600010.jsonl" "$(( FIXED_START * 1000 ))" "$WORK" <<'PY'
import json, sys
path, created, workspace = sys.argv[1:4]
sid = path.rsplit("/", 1)[1].removesuffix(".jsonl")
with open(path, "w") as f:
    f.write(json.dumps({"type": "header", "id": sid, "model": "m",
                        "workspace": workspace, "created": int(created)}) + "\n")
PY
assert_eq "relocated store wins" "${FIXED_START}000-b2c3d4e5f600010" \
	"$(YAPL_SESSION_DIR="$ALT" get_yapl_session 4244 'yapl' "$WORK")"

echo "== extract_cli_args: session/prompt flags stripped, rest replayed =="
assert_eq "--resume stripped" "--model ista-np1" \
	"$(extract_cli_args yapl "yapl --resume $SID_NEW --model ista-np1")"
assert_eq "-p stripped" "--model x" \
	"$(extract_cli_args yapl "yapl -p hello --model x")"
assert_eq "bare launch has no args" "" "$(extract_cli_args yapl "yapl")"
assert_eq "credential flag stripped" "--model m" \
	"$(extract_cli_args yapl "yapl --api-key sk-xxx --model m")"

echo
echo "yapl unit tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]