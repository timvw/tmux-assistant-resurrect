#!/usr/bin/env bash
# Hermetic unit tests for Mistral Vibe CLI session detection / extraction.
#
# Needs no vibe binary and no tmux: sources the library functions directly and
# drives them against a fixture $VIBE_HOME/logs/session store (active/<uuid>
# .lock.json leases, unified/<uuid>/ and legacy session_<ts>_<hex>/ payloads)
# plus a fake `pid ppid` table (ASSISTANT_PS_TABLE). Run with:
# bash test/vibe-unit-tests.sh  (or: just test-vibe)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

SANDBOX="$(mktemp -d)"
# End-of-run sentinel: a suite that stops early (a parse error, an unexpected
# exit) must fail loudly. bash 3.2 can abort mid-file on a parse error and still
# exit 0, which once let this suite report success after running 39 of 49
# assertions.
REACHED_END=0
_vibe_suite_exit() {
	local rc=$?
	rm -rf "$SANDBOX"
	if [ "$REACHED_END" != 1 ]; then
		echo "vibe unit tests: FAILED -- the suite stopped before its last assertion" >&2
		exit 1
	fi
	exit "$rc"
}
trap _vibe_suite_exit EXIT
trap 'exit 1' INT TERM
export VIBE_HOME="$SANDBOX/.vibe"
export TMUX_RESURRECT_DIR="$SANDBOX/resurrect"
export TMUX_ASSISTANT_RESURRECT_DIR="$SANDBOX/state"
SESS="$VIBE_HOME/logs/session"
mkdir -p "$SESS/active" "$SESS/unified" "$TMUX_RESURRECT_DIR" "$TMUX_ASSISTANT_RESURRECT_DIR"

# shellcheck source=../scripts/lib-detect.sh
source "$REPO_DIR/scripts/lib-detect.sh"
# shellcheck source=../scripts/save-assistant-sessions.sh
source "$REPO_DIR/scripts/save-assistant-sessions.sh" >/dev/null 2>&1
# shellcheck source=../scripts/lib-replay.sh
source "$REPO_DIR/scripts/lib-replay.sh"
# shellcheck source=lib-assert.sh
source "$REPO_DIR/test/lib-assert.sh"

# PIDs are fake, so process start times are unknown and the stale-lease check
# is advisory (reports "not stale"). The recycled-PID case is covered below by
# overriding get_process_start_epoch. Stub it here so a real process that
# happens to hold one of these low PIDs on the test machine (e.g. a CI runner
# booted after the fixtures' dated leases) cannot make them look stale.
get_process_start_epoch() { :; }
SID_A="aaaaaaaa-1111-4111-8111-000000000001"
SID_B="bbbbbbbb-2222-4222-8222-000000000002"
SID_DEAD="dddddddd-4444-4444-8444-000000000004"
SID_OLD="cccccccc-3333-4333-8333-000000000003"
SID_NEW="eeeeeeee-5555-4555-8555-000000000005"
SID_NODIR="abababab-6666-4666-8666-000000000006"
SID_BAD="not-a-uuid"
SID_LEGACY="0468620a-bc50-b429-f201-6bcdc344f834"
SID_LEGACY2="11112222-3333-4333-8333-444444444444"

mk_lease() { # sid process_id [mtime]
	printf '{"acquired_at":"2026-12-05T10:00:00.000Z","lease_version":1,"process_id":%s,"session_id":"%s"}' "$2" "$1" >"$SESS/active/$1.lock.json"
	[ -n "${3:-}" ] || return 0
	touch -d "$3" "$SESS/active/$1.lock.json"
}
mk_unified() { # sid cwd [mtime]
	mkdir -p "$SESS/unified/$1"
	printf '{"session_id":"%s","environment":{"working_directory":"%s"}}' "$1" "${2:-/work}" >"$SESS/unified/$1/meta.json"
	[ -n "${3:-}" ] || return 0
	touch -d "$3" "$SESS/unified/$1/meta.json"
}
mk_legacy() { # dirname sid cwd [mtime]
	mkdir -p "$SESS/$1"
	printf '{"session_id":"%s","environment":{"working_directory":"%s"}}' "$2" "$3" >"$SESS/$1/meta.json"
	[ -n "${4:-}" ] || return 0
	touch -d "$4" "$SESS/$1/meta.json"
}

# Pane A: vibe(100) -> vibe-rs(101) -> vibe-app-server(102)... lease held by 102
# Pane B: vibe(200) -> ... -> 202, same cwd as A
# Pane C: vibe(300) -> ... -> 302, switched sessions in-TUI (two leases)
# Pane D: vibe(400) -> ... -> 402, lease but no session payload
mk_unified "$SID_A" /work/a "2026-12-05 10:00:00"
mk_unified "$SID_B" /work/a "2026-12-05 12:00:00"
mk_unified "$SID_OLD" /work/c "2026-12-01 09:00:00"
mk_unified "$SID_NEW" /work/c "2026-12-05 11:00:00"
mk_lease "$SID_A" 102
mk_lease "$SID_B" 202
# Dead owner: a PID no test queries. (999 is the "unrelated process" the
# fallback tests resolve, so it must not own a lease itself.)
mk_lease "$SID_DEAD" 990
mk_lease "$SID_OLD" 302 "2026-12-01 09:00:00"
mk_lease "$SID_NEW" 302 "2026-12-05 11:00:00"
mk_lease "$SID_NODIR" 402
mk_lease "$SID_BAD" 502
mk_legacy "session_20260528_183737_0468620a" "$SID_LEGACY" /work/legacy "2026-05-28 18:37:37"
mk_legacy "session_20260602_101010_11112222" "$SID_LEGACY2" /work/legacy "2026-06-02 10:10:10"
export ASSISTANT_PS_TABLE="1 0
100 1
101 100
102 101
200 1
201 200
202 201
300 1
301 300
302 301
400 1
401 400
402 401
500 1
501 500
502 501"

echo "== detect_tool =="
assert_eq "bare vibe"                    "vibe" "$(detect_tool 'vibe')"
assert_eq "vibe with flags"              "vibe" "$(detect_tool 'vibe --model devstral --continue')"
assert_eq "abs path launcher"            "vibe" "$(detect_tool '/home/u/.local/bin/vibe --resume abc12345')"
assert_eq "vibe-rs binary"               "vibe" "$(detect_tool '/home/u/.local/share/uv/tools/mistral-vibe/lib/python3.13/site-packages/vibe/_bin/vibe-rs --resume 9377da6a')"
assert_eq "script via bash"              "vibe" "$(detect_tool 'bash /opt/vibe --continue')"
assert_eq "path argument is not vibe"    ""     "$(detect_tool 'vim /tmp/vibe')"
assert_eq "python arg is not vibe"       ""     "$(detect_tool 'python3 worker.py --profile vibe')"
assert_eq "app-server child alone"       ""     "$(detect_tool 'python3 /x/bin/vibe-app-server --experimental-harness')"

echo "== awk detect_tool (same rules) =="
awk_detect() { printf '%s\n' "$1" | awk -v classify_only=1 -f "$REPO_DIR/scripts/lib-detect.awk"; }
assert_eq "awk bare vibe"      "vibe" "$(awk_detect 'vibe')"
assert_eq "awk vibe-rs path"   "vibe" "$(awk_detect '/x/_bin/vibe-rs --resume 9377da6a')"
assert_eq "awk bash script"    "vibe" "$(awk_detect 'bash /opt/vibe')"
assert_eq "awk vim /tmp/vibe"  ""     "$(awk_detect 'vim /tmp/vibe')"

echo "== get_vibe_session: active lease owned by the pane's process tree =="
assert_eq "pane A -> session A"                  "$SID_A" "$(get_vibe_session 100 'vibe')"
assert_eq "pane B same cwd -> session B"         "$SID_B" "$(get_vibe_session 200 'vibe --continue')"
assert_eq "in-TUI switch -> newest lease"        "$SID_NEW" "$(get_vibe_session 300 'vibe')"
assert_eq "lease without session payload -> nothing" "" "$(get_vibe_session 400 'vibe')"
assert_eq "unrelated pid -> nothing"             "" "$(get_vibe_session 999 'vibe')"
assert_eq "malformed lease sid skipped, then argv/cwd" "" "$(get_vibe_session 500 'vibe')"

echo "== get_vibe_session: --resume argv fallback =="
assert_eq "argv --resume full uuid"        "$SID_A" "$(get_vibe_session 999 "vibe-rs --resume $SID_A")"
assert_eq "argv --resume= full uuid"       "$SID_A" "$(get_vibe_session 999 "vibe --resume=$SID_A")"
assert_eq "argv --resume 8-hex expands"    "$SID_A" "$(get_vibe_session 999 "vibe-rs --resume aaaaaaaa")"
assert_eq "argv --resume bare picker"      ""       "$(get_vibe_session 999 'vibe --resume')"
assert_eq "argv non-hex after --resume"    ""       "$(get_vibe_session 999 'vibe --resume ../etc')"
assert_eq "argv --resume deleted full uuid"  ""       "$(get_vibe_session 999 "vibe --resume $SID_NODIR")"
assert_eq "argv deleted uuid: no cwd guess" ""       "$(get_vibe_session 999 "vibe --resume $SID_NODIR" /work/a 1)"
assert_eq "argv unknown 8-hex prefix kept"  "12345678" "$(get_vibe_session 999 'vibe --resume 12345678')"
assert_eq "lock wins over argv"            "$SID_A" "$(get_vibe_session 100 "vibe --resume $SID_B")"

echo "== get_vibe_session: cwd-scoped meta.json fallback (pass 2) =="
assert_eq "legacy meta match, newest wins" "$SID_LEGACY2" "$(get_vibe_session 999 'vibe --continue' /work/legacy)"
assert_eq "unified meta match, newest wins" "$SID_B"     "$(get_vibe_session 999 'vibe' /work/a)"
assert_eq "no cwd match -> nothing"        ""             "$(get_vibe_session 999 'vibe' /nowhere)"

echo "== lease parsing: pretty-printed and malformed leases =="
SID_PRETTY="9f9f9f9f-7777-4777-8777-000000000007"
mk_unified "$SID_PRETTY" /work/pretty
printf '{\n  "acquired_at": "2026-12-05T10:00:00.000Z",\n  "lease_version": 1,\n  "process_id": 702,\n  "session_id": "%s"\n}\n' \
	"$SID_PRETTY" >"$SESS/active/$SID_PRETTY.lock.json"
printf '{"process_id": 702, "session_id": ' >"$SESS/active/00000000-truncated.lock.json"
printf '' >"$SESS/active/00000000-empty.lock.json"
ASSISTANT_PS_TABLE="$ASSISTANT_PS_TABLE
700 1
701 700
702 701"
assert_eq "pretty-printed lease is read" "$SID_PRETTY" "$(get_vibe_session 700 'vibe')"
assert_eq "malformed leases do not hide valid ones" "$SID_A" "$(get_vibe_session 100 'vibe')"
rm -f "$SESS/active/00000000-truncated.lock.json" "$SESS/active/00000000-empty.lock.json"

echo "== payload check: a full UUID needs its own payload, not a prefix sibling =="
SID_TWIN="9f9f9f9f-8888-4888-8888-000000000008"   # shares SID_PRETTY's 8-hex prefix
mk_lease "$SID_TWIN" 802
ASSISTANT_PS_TABLE="$ASSISTANT_PS_TABLE
800 1
801 800
802 801"
assert_eq "lease for a deleted session with a prefix twin -> nothing" "" \
	"$(get_vibe_session 800 'vibe')"
assert_eq "_vibe_session_dir_exists: exact unified match" "yes" \
	"$(_vibe_session_dir_exists "$SESS" "$SID_PRETTY" && echo yes || echo no)"
assert_eq "_vibe_session_dir_exists: prefix twin is not a match" "no" \
	"$(_vibe_session_dir_exists "$SESS" "$SID_TWIN" && echo yes || echo no)"
assert_eq "_vibe_session_dir_exists: legacy meta names the full UUID" "yes" \
	"$(_vibe_session_dir_exists "$SESS" "$SID_LEGACY" && echo yes || echo no)"
assert_eq "_vibe_session_dir_exists: legacy dir of another full UUID" "no" \
	"$(_vibe_session_dir_exists "$SESS" "0468620a-0000-4000-8000-000000000000" && echo yes || echo no)"
assert_eq "_vibe_session_dir_exists: 8-hex prefix still matches" "yes" \
	"$(_vibe_session_dir_exists "$SESS" 0468620a && echo yes || echo no)"
rm -f "$SESS/active/$SID_TWIN.lock.json"

echo "== cwd fallback is deferred to resolver pass 2 =="
assert_eq "pass 1 (deferral off): no cwd guess" "" "$(get_vibe_session 999 'vibe' /work/a 0)"
assert_eq "pass 2 (deferral on): cwd match"     "$SID_B" "$(get_vibe_session 999 'vibe' /work/a 1)"
assert_eq "pass 1 still finds the lease"        "$SID_A" "$(get_vibe_session 100 'vibe' /work/a 0)"
assert_eq "pass 1 still uses --resume argv"     "$SID_A" "$(get_vibe_session 999 "vibe --resume $SID_A" /work/a 0)"

echo "== a live lease without its payload never falls back to a cwd guess =="
# Repro: pane D holds a live lease whose payload is not written yet; another
# session exists in the same cwd. Saving that other session would make restore
# resume an unrelated conversation.
assert_eq "owned lease, no payload, cwd match -> nothing (pass 2)" "" \
	"$(get_vibe_session 400 'vibe' /work/a 1)"
assert_eq "dead-PID lease does not block the pre-lease cwd fallback" "$SID_B" \
	"$(get_vibe_session 999 'vibe' /work/a 1)"

echo "== headless -p/--prompt runs are never resolved =="
# Repro: `vibe -p task` holds no lease; an older session matches its cwd.
assert_eq "vibe -p with cwd match -> nothing"   "" "$(get_vibe_session 999 'vibe -p do the thing' /work/a 1)"
assert_eq "vibe --prompt= with cwd match"       "" "$(get_vibe_session 999 'vibe --prompt=hi' /work/a 1)"
assert_eq "vibe --prompt-file with cwd match"   "" "$(get_vibe_session 999 'vibe --prompt-file /tmp/p' /work/a 1)"
assert_eq "headless run holding a lease"        "" "$(get_vibe_session 100 'vibe --model m -p task' /work/a 1)"
headless() { _vibe_is_headless "$1" && echo yes || echo no; }
assert_eq "headless: -p after an option value"  "yes" "$(headless 'vibe --model devstral -p x')"
assert_eq "headless: --resume picker then -p"   "yes" "$(headless 'vibe --resume -p x')"
assert_eq "headless: attached -pfoo"            "yes" "$(headless 'vibe -pfoo')"
assert_eq "headless: vibe-rs path"              "yes" "$(headless '/x/_bin/vibe-rs -p x')"
assert_eq "not headless: bare vibe"             "no"  "$(headless 'vibe')"
assert_eq "not headless: -p inside prompt text" "no"  "$(headless 'vibe fix the -p flag')"
assert_eq "not headless: --resume id"           "no"  "$(headless "vibe --resume $SID_A")"
assert_eq "not headless: after --"              "no"  "$(headless 'vibe -- -p')"

echo "== stale lease from a recycled PID is ignored =="
touch -d '2026-01-01 00:00:00' "$SESS/active/$SID_A.lock.json"
assert_eq "lease older than the owning process" "" \
	"$(get_process_start_epoch() { date +%s; }; get_vibe_session 100 'vibe')"
touch "$SESS/active/$SID_A.lock.json"

echo "== vibe_home / vibe_session_dir resolution =="
PROC="$SANDBOX/proc"
ALT="$SANDBOX/alt-vibe"
ALT_SESS="$SANDBOX/alt-sessions"
mkdir -p "$PROC/600" "$PROC/601"
printf 'VIBE_HOME=%s\0VIBE_SESSION_LOGGING_SAVE_DIR=%s\0' "$ALT" "$ALT_SESS" >"$PROC/600/environ"
printf 'PATH=/usr/bin\0' >"$PROC/601/environ"
assert_eq "process VIBE_HOME outranks the hook's" "$ALT" \
	"$(ASSISTANT_PROC_ROOT="$PROC" vibe_home 600)"
assert_eq "no process value -> hook's VIBE_HOME" "$VIBE_HOME" \
	"$(ASSISTANT_PROC_ROOT="$PROC" vibe_home 601)"
assert_eq "no VIBE_HOME anywhere -> ~/.vibe" "$HOME/.vibe" \
	"$(VIBE_HOME='' ASSISTANT_PROC_ROOT="$PROC" vibe_home 601)"
assert_eq "session dir under VIBE_HOME" "$SESS" \
	"$(ASSISTANT_PROC_ROOT="$PROC" vibe_session_dir 601)"
assert_eq "process save_dir overrides the session dir" "$ALT_SESS" \
	"$(ASSISTANT_PROC_ROOT="$PROC" vibe_session_dir 600)"
assert_eq "env save_dir overrides the session dir" "$ALT_SESS" \
	"$(VIBE_SESSION_LOGGING_SAVE_DIR="$ALT_SESS" ASSISTANT_PROC_ROOT="$PROC" vibe_session_dir 601)"

echo "== pinned_state_root / state_root_var: a non-default VIBE_HOME is recorded =="
assert_eq "process VIBE_HOME is recorded" "$ALT" \
	"$(ASSISTANT_PROC_ROOT="$PROC" pinned_state_root vibe 600)"
assert_eq "default ~/.vibe is not recorded" "" \
	"$(VIBE_HOME='' ASSISTANT_PROC_ROOT="$PROC" pinned_state_root vibe 601)"
assert_eq "state root var" "VIBE_HOME" "$(state_root_var vibe)"
assert_eq "state root default" "$HOME/.vibe" "$(state_root_default vibe)"

echo "== extract_cli_args: session selectors and headless modes are stripped =="
# Seed the help cache so the test does not depend on a vibe binary on PATH.
# A plain single-quoted string, not $(cat <<'HELP' ...): bash 3.2 mis-parses a
# quote character inside a heredoc nested in a command substitution.
_TOOL_HELP_vibe='Usage: vibe [OPTIONS] [INITIAL_PROMPT]
  -c, --continue          Continue the last session in this folder
      --resume [<RESUME>] Resume a session
  -p, --prompt [<PROMPT>] Headless mode
      --prompt-file <PATH>
      --model <ALIAS>
      --agent <NAME>
      --add-dir <ADD_DIR>
      --auto-approve'
assert_eq "keeps flags, drops --resume <id>" "--model devstral --auto-approve" \
	"$(extract_cli_args vibe "vibe --model devstral --resume $SID_A --auto-approve")"
assert_eq "drops --resume=<id>" "--model devstral" \
	"$(extract_cli_args vibe "vibe --resume=$SID_A --model devstral")"
assert_eq "drops boolean -c/--continue without eating the next word" "--model devstral" \
	"$(extract_cli_args vibe "vibe -c --model devstral")"
assert_eq "drops --continue" "" "$(extract_cli_args vibe "vibe --continue")"
assert_eq "drops -p and the prompt tail" "" \
	"$(extract_cli_args vibe "vibe -p do the thing --model devstral")"
assert_eq "drops --prompt and the prompt tail" "" \
	"$(extract_cli_args vibe "vibe --prompt do the thing")"
assert_eq "drops --prompt-file with its value" "--model devstral" \
	"$(extract_cli_args vibe "vibe --prompt-file /tmp/p.txt --model devstral")"
assert_eq "drops positional prompt after --resume id" "" \
	"$(extract_cli_args vibe "vibe --resume $SID_A hello there")"
assert_eq "keeps recognized option values, drops positional" "--add-dir /x --model m" \
	"$(extract_cli_args vibe "vibe --add-dir /x --model m some prompt")"
assert_eq "bare vibe -> empty" "" "$(extract_cli_args vibe "vibe")"
assert_eq "vibe-rs launcher path stripped" "--auto-approve" \
	"$(extract_cli_args vibe "/x/_bin/vibe-rs --resume aaaaaaaa --auto-approve")"

REACHED_END=1
echo
echo "vibe unit tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
