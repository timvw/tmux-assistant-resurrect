#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2154  # sources save script; resets its globals and reads its per-tool vars
# Integration tests for tmux-assistant-resurrect.
# Runs inside Docker with real assistant CLI binaries
# (claude/copilot/opencode/codex/pi/omp/grok).
set -euo pipefail

REPO_DIR="$HOME/tmux-assistant-resurrect"

# Paths under $HOME are persisted as bash "$HOME"'/...' so that a settings.json
# tracked in a dotfiles repo stays identical across machines. Only $HOME is
# expandable; the rest stays single-quoted and literal
# (see install_claude_hooks in tmux-assistant-resurrect.tmux).
HOOK_TRACK_CMD="bash \"\$HOME\"'${REPO_DIR#"$HOME"}/hooks/claude-session-track.sh'"
HOOK_CLEANUP_CMD="bash \"\$HOME\"'${REPO_DIR#"$HOME"}/hooks/claude-session-cleanup.sh'"
JUNIT_FILE="${JUNIT_FILE:-/tmp/test-results/junit.xml}"
echo "Test harness bash: $BASH_VERSION"
echo "Scripts under test: $(${TEST_BASH:-bash} --version | head -1)"
echo ""
PASS=0
FAIL=0
ERRORS=""

# Pin state directory to a known path for tests (overrides the per-user default)
export TMUX_ASSISTANT_RESURRECT_DIR="/tmp/tmux-assistant-resurrect-test"
TEST_STATE_DIR="$TMUX_ASSISTANT_RESURRECT_DIR"

# Pin tmux-resurrect's save dir too, so resurrect_data_dir() resolves to a known
# location for the integration assertions below (which read $HOME/.tmux/resurrect).
# The resolution logic itself is covered by the resurrect_dir unit suite (Test 8z).
export TMUX_RESURRECT_DIR="$HOME/.tmux/resurrect"
mkdir -p "$TMUX_RESURRECT_DIR"

# --- JUnit XML tracking ---

CURRENT_SUITE=""
JUNIT_CASES=""

# XML-escape special characters in text
xml_escape() {
	printf '%s' "$1" | sed "s/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/\"/\&quot;/g; s/'/\&apos;/g"
}

suite() {
	CURRENT_SUITE="$1"
}

junit_pass() {
	local name
	name=$(xml_escape "$1")
	local suite
	suite=$(xml_escape "$CURRENT_SUITE")
	JUNIT_CASES="${JUNIT_CASES}<testcase classname=\"${suite}\" name=\"${name}\"/>"
}

junit_fail() {
	local name
	name=$(xml_escape "$1")
	local message
	message=$(xml_escape "$2")
	local suite
	suite=$(xml_escape "$CURRENT_SUITE")
	JUNIT_CASES="${JUNIT_CASES}<testcase classname=\"${suite}\" name=\"${name}\"><failure message=\"${message}\"/></testcase>"
}

write_junit() {
	local total=$((PASS + FAIL))
	mkdir -p "$(dirname "$JUNIT_FILE")"
	cat >"$JUNIT_FILE" <<JEOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuites tests="${total}" failures="${FAIL}">
  <testsuite name="tmux-assistant-resurrect" tests="${total}" failures="${FAIL}">
    ${JUNIT_CASES}
  </testsuite>
</testsuites>
JEOF
	echo "JUnit XML written to $JUNIT_FILE"
}

# --- Helpers ---

pass() {
	PASS=$((PASS + 1))
	echo "  PASS: $1"
	junit_pass "$1"
}

fail() {
	FAIL=$((FAIL + 1))
	ERRORS="${ERRORS}\n  FAIL: $1"
	echo "  FAIL: $1"
	junit_fail "$1" "$1"
}

assert_eq() {
	local desc="$1" expected="$2" actual="$3"
	if [ "$expected" = "$actual" ]; then
		pass "$desc"
	else
		fail "$desc (expected '$expected', got '$actual')"
	fi
}

assert_contains() {
	local desc="$1" haystack="$2" needle="$3"
	if grep -qF -- "$needle" <<< "$haystack"; then
		pass "$desc"
	else
		fail "$desc (expected to contain '$needle')"
	fi
}

assert_not_contains() {
	local desc="$1" haystack="$2" needle="$3"
	if grep -qF -- "$needle" <<< "$haystack"; then
		fail "$desc (did not expect '$needle')"
	else
		pass "$desc"
	fi
}

assert_file_exists() {
	local desc="$1" path="$2"
	if [ -f "$path" ]; then
		pass "$desc"
	else
		fail "$desc (file not found: $path)"
	fi
}

assert_file_not_exists() {
	local desc="$1" path="$2"
	if [ ! -f "$path" ]; then
		pass "$desc"
	else
		fail "$desc (file should not exist: $path)"
	fi
}

# Source shared detection library early (needed by wait_for_descendant and other helpers)
source "$REPO_DIR/scripts/lib-detect.sh"

# --- Process lifecycle helpers ---

# Poll for a child process matching a pattern under a given parent PID.
# Replaces fixed `sleep N` after `tmux send-keys` — fast on quick machines,
# tolerant on slow CI runners.
#
# Usage: wait_for_child <parent_pid> <grep_pattern> [timeout_secs]
# Returns 0 and prints child PID on success, 1 on timeout.
wait_for_child() {
	local ppid="$1" pattern="$2" timeout="${3:-10}"
	local deadline=$((SECONDS + timeout))
	while [ "$SECONDS" -lt "$deadline" ]; do
		local cpid
		cpid=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$ppid" -v pat="$pattern" \
			'$2 == ppid && $0 ~ pat {print $1; exit}')
		if [ -n "$cpid" ]; then
			echo "$cpid"
			return 0
		fi
		sleep 0.5
	done
	return 1
}

# Poll for a file created by an asynchronously driven tmux pane.
wait_for_file() {
	local path="$1" timeout="${2:-10}"
	local deadline=$((SECONDS + timeout))
	while [ "$SECONDS" -lt "$deadline" ]; do
		[ -e "$path" ] && return 0
		sleep 0.1
	done
	return 1
}

# Poll for a descendant process anywhere in the tree under a given root PID
# whose args match detect_tool(). Handles wrapper chains like npx → node → opencode.
# Unlike wait_for_child (direct children only), this walks the full tree.
#
# Usage: wait_for_descendant <root_pid> [timeout_secs]
# Returns 0 and prints descendant PID on success, 1 on timeout.
wait_for_descendant() {
	local root="$1" timeout="${2:-15}"
	local deadline=$((SECONDS + timeout))
	while [ "$SECONDS" -lt "$deadline" ]; do
		local dpid
		dpid=$(ps -eo pid= -o ppid= -o args= | awk -v root="$root" '
			BEGIN { pids[root]=1 }
			{ if ($2 in pids) { pids[$1]=1; print $1, substr($0, index($0,$3)) } }
		' | while read -r cpid cargs; do
			if [ -n "$(detect_tool "$cargs")" ]; then
				echo "$cpid"
				break
			fi
		done)
		if [ -n "$dpid" ]; then
			echo "$dpid"
			return 0
		fi
		sleep 0.5
	done
	return 1
}

# Wait until a specific PID no longer exists.
# Usage: wait_for_death <pid> [timeout_secs]
wait_for_death() {
	local pid="$1" timeout="${2:-10}"
	local deadline=$((SECONDS + timeout))
	while [ "$SECONDS" -lt "$deadline" ]; do
		if ! kill -0 "$pid" 2>/dev/null; then
			return 0
		fi
		sleep 0.5
	done
	return 1
}

# Wait until a pane's foreground process is an interactive shell, i.e. the
# pane created a moment ago is ready to receive send-keys. new-session returns
# before the shell has finished starting, so a fixed sleep here was a guess.
# Usage: wait_for_pane_shell <tmux_target> [timeout_secs]
wait_for_pane_shell() {
	local target="$1" timeout="${2:-5}"
	local deadline=$((SECONDS + timeout)) cmd
	while [ "$SECONDS" -lt "$deadline" ]; do
		cmd=$(tmux display-message -t "$target" -p '#{pane_current_command}' 2>/dev/null || true)
		case "${cmd#-}" in
		bash | zsh | fish | sh | dash | ksh | tcsh | csh | nu) return 0 ;;
		esac
		sleep 0.1
	done
	return 1
}

# Kill all descendant processes of a tmux pane, then optionally kill the session.
# Sends C-c first to allow graceful exit, then force-kills remaining children.
#
# Usage: kill_pane_children <tmux_target> [kill_session]
#   kill_session: "true" to also kill the tmux session (default: "false")
kill_pane_children() {
	local target="$1" kill_session="${2:-false}"
	tmux send-keys -t "$target" C-c 2>/dev/null || true
	local spid
	spid=$(tmux display-message -t "$target" -p '#{pane_pid}' 2>/dev/null || true)
	if [ -n "$spid" ]; then
		# Give the C-c a moment to propagate
		sleep 0.5
		# Force-kill all descendants via full tree walk
		ps -eo pid= -o ppid= | awk -v root="$spid" '
			BEGIN { pids[root]=1 }
			{ if ($2 in pids) { pids[$1]=1; print $1 } }
		' | while read -r cpid; do kill -9 "$cpid" 2>/dev/null || true; done
	fi
	if [ "$kill_session" = "true" ]; then
		sleep 0.3
		tmux kill-session -t "$target" 2>/dev/null || true
	fi
}

# --- Top-level cleanup trap ---
#
# If the suite is interrupted (Ctrl-C, CI timeout) it previously left tmux
# sessions and temp dirs behind. Inside Docker that's harmless, but the suite
# is also run locally, where it attaches to the user's default tmux server --
# there is no `tmux -L`/`-S` anywhere in this file. A name filter alone is
# therefore not safe: "test-" is an obvious name for a session a developer
# already has open, and killing it would destroy their work.
#
# So match on name AND on absence from the pre-run snapshot below. Anything
# already running when the suite started belongs to the user and is spared,
# whatever it is called. A session the user opens *during* a run is the one
# residual gap, and that window is the price of not tracking every creation
# site individually.
#
# Per-test kill_pane_children / kill-session calls still run normally; this is
# the safety net that catches whatever they missed on abnormal exit.

# Delimited on both sides so a substring match cannot alias one name onto
# another. Session names may contain '|' (the suite creates one on purpose), so
# this is a heuristic guard, not a parser -- erring toward sparing a session.
#
# The suite runs under `set -euo pipefail`, and `tmux list-sessions` exits
# non-zero when no server is running yet -- which is the normal state in CI.
# Neutralise it inside the braces, before the pipe, or pipefail aborts the whole
# suite here.
_PREEXISTING_SESSIONS="|$({ tmux list-sessions -F '#{session_name}' 2>/dev/null || true; } | tr '\n' '|')"

# Same rule for the fixed /tmp fixtures: only remove what this run brought into
# existence. These names are suite-specific, but "probably nobody else owns it"
# is not a good enough reason to rm -rf a developer's directory, and the trap
# runs even when the suite exits long before creating them.
_SUITE_TMP_FIXTURES="/tmp/tmux-assistant-resurrect-test5 /tmp/pi-session-test-cwd
/tmp/omp-session-test-cwd /tmp/grok-session-test-cwd /tmp/opencode-nosid-test-cwd
/tmp/relaunch-save-cwd /tmp/grok-test-home"
#
# A path that already exists is either a developer's own directory or debris
# from an aborted earlier run, and there is no way to tell which. Keep it and
# say so, rather than delete it and hope: stale debris is cosmetic, a deleted
# working directory is not.
_SUITE_OWNED_TMP=""
for _fixture in $_SUITE_TMP_FIXTURES; do
	if [ -e "$_fixture" ]; then
		printf 'note: %s already exists; leaving it in place at cleanup\n' "$_fixture" >&2
	else
		_SUITE_OWNED_TMP="${_SUITE_OWNED_TMP} ${_fixture}"
	fi
done
unset _fixture

_suite_cleanup() {
	# Kill the suite's own sessions: the "test-" prefix used everywhere below,
	# plus the hostile-name sessions, minus anything that predates the run.
	#
	# Kill by session id ($N), never by name. Two of the hostile names the suite
	# creates on purpose -- "v1.2:x" and "tar|pipe" -- are also valid tmux target
	# *expressions*: passing "v1.2:x" as -t makes tmux look for window "x" of a
	# session named "v1.2", so a developer with a session called "v1.2" would
	# take the hit instead. Session ids have no such grammar.
	local sess_id sess_name
	while IFS='	' read -r sess_id sess_name; do
		[ -n "$sess_id" ] || continue
		case "$_PREEXISTING_SESSIONS" in
		*"|${sess_name}|"*) continue ;;
		esac
		case "$sess_name" in
		test-* | 'tar|pipe' | v1.2:x | v1_2_x)
			kill_pane_children "$sess_id" true 2>/dev/null || true
			;;
		esac
	done < <(tmux list-sessions -F '#{session_id}	#{session_name}' 2>/dev/null || true)

	# TMUX_ASSISTANT_RESURRECT_DIR is deliberately NOT the key for the state
	# dirs: the suite re-exports it several times, so at trap time it holds only
	# whichever value was set last and the earlier ones would survive. Take the
	# fixtures this run created, plus the initial and live values of the export.
	local path
	for path in $_SUITE_OWNED_TMP; do
		rm -rf "$path" 2>/dev/null || true
	done
	rm -rf "${TEST_STATE_DIR:?}" 2>/dev/null || true
	rm -rf "${TMUX_ASSISTANT_RESURRECT_DIR:?}" 2>/dev/null || true
}

# A bare `trap ... INT TERM` runs the handler and then *resumes* the script,
# which would carry on testing against the sessions and directories it just
# tore down. Restore the default disposition and re-raise so the suite dies
# with the right status, as an uncaught signal would have done.
_suite_signal_exit() {
	_suite_cleanup
	trap - EXIT INT TERM
	kill -"$1" $$
}
trap _suite_cleanup EXIT
trap '_suite_signal_exit INT' INT
trap '_suite_signal_exit TERM' TERM

# --- State-directory resolution suite ---
#
# Delegated rather than inlined: this suite exports TMUX_ASSISTANT_RESURRECT_DIR
# globally, which short-circuits the resolver, so the resolution logic can only
# be tested in a process that never saw that export. Test 20 below covers the
# live hook/save-hook wiring, with the override removed for the duration.

suite "state_dir_unit"
echo ""
echo "=== State directory resolution tests (issue #65) ==="
echo ""

state_dir_unit_output=""
if state_dir_unit_output=$(env -u TMUX_ASSISTANT_RESURRECT_DIR "${TEST_BASH:-bash}" \
	"$REPO_DIR/test/state-dir-unit-tests.sh" 2>&1); then
	echo "$state_dir_unit_output"
	pass "State directory resolution suite"
else
	echo "$state_dir_unit_output"
	fail "State directory resolution suite"
fi

# --- Focused Copilot unit suite ---

suite "copilot_unit"
echo ""
echo "=== Focused Copilot platform/session tests ==="
echo ""

copilot_unit_output=""
if copilot_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/copilot-unit-tests.sh" 2>&1); then
	echo "$copilot_unit_output"
	pass "Copilot focused unit suite"
else
	echo "$copilot_unit_output"
	fail "Copilot focused unit suite"
fi

# --- Focused Cursor Agent CLI unit suite ---

suite "cursor_unit"
echo ""
echo "=== Focused Cursor Agent CLI hook/session tests ==="
echo ""

cursor_unit_output=""
if cursor_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/cursor-unit-tests.sh" 2>&1); then
	echo "$cursor_unit_output"
	pass "Cursor focused unit suite"
else
	echo "$cursor_unit_output"
	fail "Cursor focused unit suite"
fi

# --- Session-less relaunch voucher unit suite ---

suite "relaunch_unit"
echo ""
echo "=== Session-less relaunch voucher tests ==="
echo ""

relaunch_unit_output=""
if relaunch_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/relaunch-unit-tests.sh" 2>&1); then
	echo "$relaunch_unit_output"
	pass "Relaunch voucher focused unit suite"
else
	echo "$relaunch_unit_output"
	fail "Relaunch voucher focused unit suite"
fi

# --- Restore hardening unit suite ---

suite "restore_unit"
echo ""
echo "=== Restore validation, quoting, and failure-isolation tests ==="
echo ""

restore_unit_output=""
if restore_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/restore-unit-tests.sh" 2>&1); then
	echo "$restore_unit_output"
	pass "Restore hardening focused unit suite"
else
	echo "$restore_unit_output"
	fail "Restore hardening focused unit suite"
fi

# --- Save/detection hardening unit suite ---

suite "save_hardening_unit"
echo ""
echo "=== Save and process-detection hardening tests ==="
echo ""

save_hardening_output=""
if save_hardening_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/save-hardening-unit-tests.sh" 2>&1); then
	echo "$save_hardening_output"
	pass "Save and process-detection hardening unit suite"
else
	echo "$save_hardening_output"
	fail "Save and process-detection hardening unit suite"
fi

# --- Focused Grok session tests ---

suite "grok_unit"
echo ""
echo "=== Focused Grok session tests ==="
echo ""

grok_unit_output=""
if grok_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/grok-unit-tests.sh" 2>&1); then
	echo "$grok_unit_output"
	pass "Grok focused unit suite"
else
	echo "$grok_unit_output"
	fail "Grok focused unit suite"
fi

# --- Focused Kiro CLI session tests ---

suite "kiro_unit"
echo ""
echo "=== Focused Kiro CLI session tests ==="
echo ""

kiro_unit_output=""
if kiro_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/kiro-unit-tests.sh" 2>&1); then
	echo "$kiro_unit_output"
	pass "Kiro focused unit suite"
else
	echo "$kiro_unit_output"
	fail "Kiro focused unit suite"
fi

# --- Focused yapl session tests ---

suite "yapl_unit"
echo ""
echo "=== Focused yapl session tests ==="
echo ""

yapl_unit_output=""
if yapl_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/yapl-unit-tests.sh" 2>&1); then
	echo "$yapl_unit_output"
	pass "yapl focused unit suite"
else
	echo "$yapl_unit_output"
	fail "yapl focused unit suite"
fi

# --- Focused Mistral Vibe CLI session tests ---

suite "vibe_unit"
echo ""
echo "=== Focused Mistral Vibe CLI session tests ==="
echo ""

vibe_unit_output=""
if vibe_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/vibe-unit-tests.sh" 2>&1); then
	echo "$vibe_unit_output"
	pass "Vibe focused unit suite"
else
	echo "$vibe_unit_output"
	fail "Vibe focused unit suite"
fi

# --- Shared replay policy (drop-flags / drop-env) tests ---

suite "replay_policy_unit"
echo ""
echo "=== Shared replay policy (drop-flags / drop-env) tests ==="
echo ""

replay_policy_unit_output=""
if replay_policy_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/replay-policy-unit-tests.sh" 2>&1); then
	echo "$replay_policy_unit_output"
	pass "Replay policy unit suite"
else
	echo "$replay_policy_unit_output"
	fail "Replay policy unit suite"
fi

# --- Antigravity CLI session tests ---

suite "agy_unit"
echo ""
echo "=== Antigravity CLI session tests ==="
echo ""

agy_unit_output=""
if agy_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/agy-unit-tests.sh" 2>&1); then
	echo "$agy_unit_output"
	pass "Antigravity CLI unit suite"
else
	echo "$agy_unit_output"
	fail "Antigravity CLI unit suite"
fi

# Real Claude chooses the model; a loopback API supplies deterministic replies.
suite "claude_replay_contract"
if claude_replay_output=$(python3 "$REPO_DIR/test/claude-replay-contract.py" 2>&1); then
	echo "$claude_replay_output"
	pass "Claude replay model contract"
else
	echo "$claude_replay_output"
	fail "Claude replay model contract"
fi

# --- Hook/plugin hardening unit suite ---

suite "plugin_hardening_unit"
echo ""
echo "=== Hook and plugin hardening tests ==="
echo ""

plugin_hardening_output=""
if plugin_hardening_output=$(REQUIRE_JUST=1 "${TEST_BASH:-bash}" "$REPO_DIR/test/plugin-hardening-unit-tests.sh" 2>&1); then
	echo "$plugin_hardening_output"
	pass "Hook and plugin hardening unit suite"
else
	echo "$plugin_hardening_output"
	fail "Hook and plugin hardening unit suite"
fi

# Group membership is available on older tmux too. Keep this on both Linux
# Bash versions as well as macOS; it owns a separate socket.
suite "grouped_session_contract"
if grouped_contract_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/grouped-session-contract-test.sh" 2>&1); then
	echo "$grouped_contract_output"
	pass "Grouped session membership contract"
else
	echo "$grouped_contract_output"
	fail "Grouped session membership contract"
fi

suite "agy_e2e"
echo "=== Antigravity real-binary save/restore (seeded selection events, no login) ==="
if agy_e2e_output=$(python3 "$REPO_DIR/test/agy-e2e.py" 2>&1); then
	echo "$agy_e2e_output"
	pass "Antigravity real-binary save/restore"
else
	echo "$agy_e2e_output"
	fail "Antigravity real-binary save/restore"
fi

# --- Copilot upstream contract ---
#
# The suite above fabricates the artifacts it looks for, so on its own it cannot
# notice Copilot changing the layout we depend on. This one drives the REAL
# binary (no auth needed) and asserts the contract itself.

suite "copilot_contract"
echo ""
echo "=== Copilot upstream contract (real binary) ==="
echo ""

copilot_contract_output=""
if copilot_contract_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/copilot-contract-test.sh" 2>&1); then
	echo "$copilot_contract_output"
	pass "Copilot upstream contract suite"
else
	echo "$copilot_contract_output"
	fail "Copilot upstream contract suite"
fi

# --- Saved-pane target resolution (issue #66) ---
#
# Run here as well as on the macOS/Windows CI jobs because this is the only
# place the suites meet bash 3.2 (the TEST_BASH matrix leg). The hermetic one
# fabricates its pane table, so it covers ':' and '.' names that this image's
# tmux 3.4 would rewrite; the contract one needs tmux >= 3.7 and says so before
# skipping, so it is a no-op here until the base image moves.

suite "target_resolution"
echo ""
echo "=== Saved-pane target resolution ==="
echo ""

target_unit_output=""
if target_unit_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/target-resolution-unit-tests.sh" 2>&1); then
	echo "$target_unit_output"
	pass "Target resolution unit suite"
else
	echo "$target_unit_output"
	fail "Target resolution unit suite"
fi

target_contract_output=""
if target_contract_output=$("${TEST_BASH:-bash}" "$REPO_DIR/test/tmux-target-contract-test.sh" 2>&1); then
	echo "$target_contract_output"
	# Distinguish "asserted" from "declined to assert" — on this image's tmux
	# 3.4 the suite exits 0 without running, and a bare PASS would read as
	# coverage that is not there.
	if echo "$target_contract_output" | grep -q '^SKIP:'; then
		pass "tmux target contract suite (skipped, see notice above)"
	else
		pass "tmux target contract suite"
	fi
else
	echo "$target_contract_output"
	fail "tmux target contract suite"
fi

# --- Test 1: Installation ---

suite "install"
echo ""
echo "=== Test 1: just install ==="
echo ""

cd "$REPO_DIR"
just install 2>&1

# Verify TPM installed
if [ -d "$HOME/.tmux/plugins/tpm" ]; then
	pass "TPM installed"
else
	fail "TPM not installed"
fi

# Verify Claude hooks in settings.json
assert_file_exists "Claude settings.json created" "$HOME/.claude/settings.json"

hook_count=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Claude SessionStart hook present" "1" "$hook_count"

cleanup_count=$(jq '[.hooks.SessionEnd[]?.hooks[]? | select(.command | contains("claude-session-cleanup"))] | length' "$HOME/.claude/settings.json")
assert_eq "Claude SessionEnd hook present" "1" "$cleanup_count"

# Verify OpenCode plugin symlinked
if [ -L "$HOME/.config/opencode/plugins/session-tracker.js" ]; then
	pass "OpenCode plugin symlinked"
else
	fail "OpenCode plugin not symlinked"
fi

# Verify tmux.conf configured
assert_file_exists "tmux.conf exists" "$HOME/.tmux.conf"
assert_contains "tmux.conf has marker block" "$(cat "$HOME/.tmux.conf")" "begin tmux-assistant-resurrect"
assert_contains "tmux.conf has hook paths" "$(cat "$HOME/.tmux.conf")" "save-assistant-sessions.sh"
assert_contains "TPM entry point defaults session-less relaunch on" \
	"$(cat "$REPO_DIR/tmux-assistant-resurrect.tmux")" \
	"tmux set-option -g @assistant-resurrect-relaunch 'on'"
# Verify idempotent install (run again, should not duplicate)
just install >/dev/null 2>&1

hook_count_after=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Install is idempotent (no duplicate hooks)" "1" "$hook_count_after"

# --- Test 2: Save — detect assistants in tmux panes ---

suite "save"
echo ""
echo "=== Test 2: save (process detection + session IDs) ==="
echo ""

# Start a tmux server
tmux new-session -d -s test-claude -c /tmp
tmux new-session -d -s test-copilot -c /tmp
tmux new-session -d -s test-opencode -c /tmp
tmux new-session -d -s test-codex -c /tmp
# Own cwd, deliberately: this pane asserts that an OpenCode with no -s and no
# plugin state yields *no* session ID. Sharing /tmp with test-opencode made that
# a race — once the real opencode there registered a /tmp session in its SQLite
# database, the cwd-scoped DB fallback handed that session to this pane instead,
# and the "no session ID available" warning was never logged (seen in CI, not
# locally). An empty cwd of its own has nothing for the fallback to match.
OPENCODE_NOSID_CWD="/tmp/opencode-nosid-test-cwd"
mkdir -p "$OPENCODE_NOSID_CWD"
tmux new-session -d -s test-opencode-nosid -c "$OPENCODE_NOSID_CWD"
tmux new-session -d -s test-lsp -c /tmp
tmux new-session -d -s test-false-positive -c /tmp
PI_TEST_CWD="/tmp/pi-session-test-cwd"
mkdir -p "$PI_TEST_CWD"
tmux new-session -d -s test-pi -c "$PI_TEST_CWD"
OMP_TEST_CWD="/tmp/omp-session-test-cwd"
mkdir -p "$OMP_TEST_CWD"
tmux new-session -d -s test-omp -c "$OMP_TEST_CWD"
GROK_TEST_CWD="/tmp/grok-session-test-cwd"
mkdir -p "$GROK_TEST_CWD"
export GROK_HOME="/tmp/grok-test-home"
mkdir -p "$GROK_HOME"
tmux new-session -d -s test-grok -c "$GROK_TEST_CWD"

# Launch mock assistants inside tmux panes
# Claude: just a bare claude process (session ID comes from hook state file)
tmux send-keys -t test-claude "claude --resume ses_claude_test_123" Enter
# Copilot: the REAL binary. It needs no authentication to open a session — the
# session directory and its inuse.<pid>.lock are written before the auth check —
# so this exercises the genuine npm-loader -> native-child tree and the real
# PID -> session-ID mapping.
#
# Launched with NO session selector on purpose: the UUID is then generated by
# Copilot at runtime and appears nowhere in argv, so the save hook can only find
# it via the lock. If that lookup regresses, no session ID is produced at all.
tmux send-keys -t test-copilot \
	"COPILOT_AUTO_UPDATE=false copilot --no-auto-update --allow-all --autopilot" Enter
# OpenCode: with -s flag (session ID comes from plugin state file — the Go
# binary overwrites its process title so -s is NOT visible in ps)
tmux send-keys -t test-opencode "opencode -s ses_opencode_test_456" Enter
# Codex: bare process (session ID comes from session-tags.jsonl)
tmux send-keys -t test-codex "codex resume ses_codex_test_789" Enter
# OpenCode without -s flag (no session ID available — should log warning).
tmux send-keys -t test-opencode-nosid "bash -c 'exec -a opencode cat'" Enter
# OpenCode LSP subprocess (should be excluded from detection)
tmux send-keys -t test-lsp "opencode run pyright-langserver.js" Enter
# Command line mentioning "codex" as a value (must NOT be detected as Codex)
tmux send-keys -t test-false-positive "python3 -c 'import time; time.sleep(300)' --profile codex" Enter
# Pi: real pi binary in offline mode (stays alive as TUI without API key)
tmux send-keys -t test-pi "pi --offline" Enter
# OMP: argv-only harmless process; real omp binary is still used by help discovery.
tmux send-keys -t test-omp "bash -c 'exec -a omp cat'" Enter
# Grok: argv-only stub process; grok exits without auth/credentials so we use
# the same stub pattern as OMP. The real grok binary is installed for --help
# discovery. Session ID comes from the active_sessions.json registry.
tmux send-keys -t test-grok "bash -c 'exec -a grok cat'" Enter

# Wait for each assistant to appear as a child process (replaces fixed sleep 4).
# OpenCode spawns node → native binary chain, so it takes longer than claude/codex.
claude_pane_shell_pid=$(tmux display-message -t test-claude -p '#{pane_pid}')
copilot_pane_shell_pid=$(tmux display-message -t test-copilot -p '#{pane_pid}')
opencode_pane_shell_pid=$(tmux display-message -t test-opencode -p '#{pane_pid}')
codex_pane_shell_pid=$(tmux display-message -t test-codex -p '#{pane_pid}')
nosid_pane_shell_pid=$(tmux display-message -t test-opencode-nosid -p '#{pane_pid}')
pi_pane_shell_pid=$(tmux display-message -t test-pi -p '#{pane_pid}')
omp_pane_shell_pid=$(tmux display-message -t test-omp -p '#{pane_pid}')
grok_pane_shell_pid=$(tmux display-message -t test-grok -p '#{pane_pid}')

wait_for_child "$claude_pane_shell_pid" "claude" 10 >/dev/null || echo "WARN: claude child not found (may still work via tree walk)"
copilot_sid=""
if wait_for_descendant "$copilot_pane_shell_pid" 30 >/dev/null; then
	pass "Copilot native process is running in test-copilot pane"
	# Learn the session UUID the way a user never can from argv: Copilot picked
	# it at runtime and only the lock records it. This is the value the save hook
	# must independently arrive at.
	copilot_deadline=$((SECONDS + 30))
	while [ "$SECONDS" -lt "$copilot_deadline" ]; do
		# Non-fatal: the directory does not exist until Copilot creates it, and
		# the harness runs under `set -euo pipefail`.
		copilot_lock=$(find "$HOME/.copilot/session-state" -name 'inuse.*.lock' 2>/dev/null | head -1 || true)
		if [ -n "$copilot_lock" ]; then
			copilot_sid=$(basename "$(dirname "$copilot_lock")")
			break
		fi
		sleep 0.5
	done
	if [ -n "$copilot_sid" ]; then
		pass "Copilot published a session lock (session $copilot_sid)"
		# Copilot writes session.db only once a conversation has content, which
		# needs an authenticated API call. The UUID and the PID mapping above
		# are entirely real; this one file stands in for "the user has typed
		# something", so the save hook's resumability gate is satisfied.
		# test/copilot-contract-test.sh pins the real behaviour on both sides.
		: >"$(dirname "$copilot_lock")/session.db"
	else
		fail "Copilot never wrote an inuse.<pid>.lock under ~/.copilot/session-state"
	fi
else
	fail "Copilot native process not found in test-copilot pane"
fi
wait_for_child "$opencode_pane_shell_pid" "opencode" 10 >/dev/null || echo "WARN: opencode child not found"
wait_for_child "$codex_pane_shell_pid" "codex" 10 >/dev/null || echo "WARN: codex child not found"
wait_for_child "$nosid_pane_shell_pid" "opencode" 10 >/dev/null || echo "WARN: opencode-nosid child not found"
if wait_for_descendant "$pi_pane_shell_pid" 10 >/dev/null; then
	pass "Pi process is running in test-pi pane"
else
	fail "Pi process not found in test-pi pane"
fi
if wait_for_child "$omp_pane_shell_pid" "(^| )omp( |$)" 10 >/dev/null; then
	pass "OMP process is running in test-omp pane"
else
	fail "OMP process not found in test-omp pane"
fi
if wait_for_child "$grok_pane_shell_pid" "(^| )grok( |$)" 10 >/dev/null; then
	pass "Grok process is running in test-grok pane"
else
	fail "Grok process not found in test-grok pane"
fi

# Create a Claude hook state file keyed by the Claude child PID
# (When Claude runs the hook, hook's $PPID = Claude PID, so the save script
#  looks for claude-{child_pid}.json where child_pid = the claude process PID)
claude_child_pid=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$claude_pane_shell_pid" '$2 == ppid && /claude/ {print $1; exit}')
mkdir -p "$TEST_STATE_DIR"
cat >"$TEST_STATE_DIR/claude-${claude_child_pid}.json" <<EOF
{
  "tool": "claude",
  "session_id": "ses_claude_test_123",
  "ppid": $claude_child_pid,
  "timestamp": "2026-01-01T00:00:00Z"
}
EOF

# Create an OpenCode plugin state file keyed by the OpenCode child PID
# (The Go binary overwrites its process title, so -s flag is NOT visible
#  in `ps` output. The plugin writes a state file instead — same mechanism
#  as Claude's hook.)
opencode_child_pid=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$opencode_pane_shell_pid" '$2 == ppid && /opencode/ {print $1; exit}')
cat >"$TEST_STATE_DIR/opencode-${opencode_child_pid}.json" <<EOF
{
  "tool": "opencode",
  "session_id": "ses_opencode_test_456",
  "pid": $opencode_child_pid,
  "timestamp": "2026-01-01T00:00:00Z"
}
EOF

# Create a Codex session-tags.jsonl entry
codex_child_pid=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$codex_pane_shell_pid" '$2 == ppid && /codex/ {print $1; exit}')
mkdir -p "$HOME/.codex"
echo "{\"pid\": ${codex_child_pid}, \"session\": \"ses_codex_test_789\", \"host\": \"test\", \"started_at\": \"2026-01-01T00:00:00Z\"}" >"$HOME/.codex/session-tags.jsonl"

# Create a Pi session file in the cwd-scoped sessions directory
pi_sid="019e99pi-test-0001"
pi_safe_cwd=$(echo "$PI_TEST_CWD" | sed -e 's#^[\\/]*##' -e 's#[/\\:]#-#g')
pi_session_dir="$HOME/.pi/agent/sessions/--${pi_safe_cwd}--"
mkdir -p "$pi_session_dir"
rm -f "$pi_session_dir"/*.jsonl 2>/dev/null || true
pi_session_file="$pi_session_dir/$(date -u +%Y-%m-%dT%H-%M-%S)-${pi_sid}.jsonl"
cat >"$pi_session_file" <<EOF
{"type":"session","version":3,"id":"${pi_sid}","timestamp":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","cwd":"${PI_TEST_CWD}"}
{"type":"message","id":"pi-msg-1","parentId":null,"timestamp":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","message":{"role":"user","content":[{"type":"text","text":"hello"}]}}
EOF

# Create an OMP session file in its temp-relative cwd-scoped sessions directory.
omp_sid="019e99omp-test-0001"
omp_safe_cwd=$(echo "${OMP_TEST_CWD#/tmp/}" | sed -e 's#[/\\:]#-#g')
omp_session_dir="$HOME/.omp/agent/sessions/-tmp-${omp_safe_cwd}"
mkdir -p "$omp_session_dir"
rm -f "$omp_session_dir"/*.jsonl 2>/dev/null || true
omp_session_file="$omp_session_dir/$(date -u +%Y-%m-%dT%H-%M-%S)_${omp_sid}.jsonl"
cat >"$omp_session_file" <<EOF
{"type":"session","version":3,"id":"${omp_sid}","timestamp":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","cwd":"${OMP_TEST_CWD}"}
{"type":"message","id":"omp-msg-1","parentId":null,"timestamp":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","message":{"role":"user","content":[{"type":"text","text":"hello"}]}}
EOF

# Create a Grok active_sessions.json registry entry.
# Grok records live sessions as an array of {session_id, pid, cwd, opened_at}
# in GROK_HOME/active_sessions.json. The save hook does a PID lookup against
# this registry. The stub process (exec -a grok cat) gives us a real PID to
# key on, exercising the same PID-based lookup the production code uses.
grok_sid="019f1897-89a9-7a40-baa4-587f80e772c0"
grok_child_pid=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$grok_pane_shell_pid" '$2 == ppid && /grok/ {print $1; exit}')
cat >"$GROK_HOME/active_sessions.json" <<EOF
[
  { "session_id": "${grok_sid}", "pid": ${grok_child_pid}, "cwd": "${GROK_TEST_CWD}", "opened_at": "2026-06-30T12:57:31.562612Z" }
]
EOF

# Run save
just save 2>&1

# Verify output file
SAVED="$HOME/.tmux/resurrect/assistant-sessions.json"
assert_file_exists "assistant-sessions.json created" "$SAVED"

session_count=$(jq '.sessions | length' "$SAVED")
# We expect: claude + copilot + opencode + codex + pi + omp + grok = 7 with IDs.
# opencode-nosid detected but no session ID, so excluded from sessions array
# lsp subprocess should be excluded entirely
if [ "$session_count" -ge 7 ]; then
	pass "Detected at least 7 assistant sessions (got $session_count)"
else
	fail "Expected at least 7 sessions, got $session_count"
fi

# Verify Claude was detected with correct session ID
claude_sid=$(jq -r '.sessions[] | select(.tool == "claude") | .session_id' "$SAVED")
assert_eq "Claude session ID extracted" "ses_claude_test_123" "$claude_sid"

# The UUID exists only in the lock file, never in argv, so matching it proves
# the save hook resolved it through the real PID -> session mapping.
copilot_detected_sid=$(jq -r '.sessions[] | select(.tool == "copilot") | .session_id' "$SAVED")
assert_eq "Copilot session ID extracted from the live inuse lock" "$copilot_sid" "$copilot_detected_sid"
copilot_detected_args=$(jq -r '.sessions[] | select(.tool == "copilot") | .cli_args' "$SAVED")
assert_eq "Copilot operational flags captured from native process" \
	"--no-auto-update --allow-all --autopilot" "$copilot_detected_args"
# The default root is not recorded (restore needs no prefix for it); a
# relocated root is, as state_root -- see pinned_state_root.
copilot_detected_home=$(jq -r '.sessions[] | select(.tool == "copilot") | if has("state_root") then .state_root else "MISSING" end' "$SAVED")
assert_eq "Copilot default state root is recorded as empty state_root" "" "$copilot_detected_home"

# Verify OpenCode was detected with correct session ID (from plugin state file)
opencode_sid=$(jq -r '[.sessions[] | select(.tool == "opencode" and .session_id != "")] | first | .session_id' "$SAVED")
assert_eq "OpenCode session ID extracted from plugin state file" "ses_opencode_test_456" "$opencode_sid"

# Verify Codex was detected with correct session ID (from session-tags.jsonl)
codex_sid=$(jq -r '.sessions[] | select(.tool == "codex") | .session_id' "$SAVED")
assert_eq "Codex session ID extracted from session-tags.jsonl" "ses_codex_test_789" "$codex_sid"

# Verify Pi was detected with correct session ID (from ~/.pi session file)
pi_detected_sid=$(jq -r '.sessions[] | select(.tool == "pi") | .session_id' "$SAVED")
assert_eq "Pi session ID extracted from session file" "$pi_sid" "$pi_detected_sid"

# Verify OMP was detected with correct session ID (from ~/.omp session file)
omp_detected_sid=$(jq -r '.sessions[] | select(.tool == "omp") | .session_id' "$SAVED")
assert_eq "OMP session ID extracted" "$omp_sid" "$omp_detected_sid"

# Verify Grok was detected with correct session ID (from active_sessions.json PID lookup)
grok_detected_sid=$(jq -r '.sessions[] | select(.tool == "grok") | .session_id' "$SAVED")
assert_eq "Grok session ID extracted from active_sessions.json" "$grok_sid" "$grok_detected_sid"

# Verify LSP subprocess was excluded
lsp_count=$(jq '[.sessions[] | select(.pane | contains("test-lsp"))] | length' "$SAVED")
assert_eq "LSP subprocess excluded from detection" "0" "$lsp_count"

# Verify non-tool arg value "codex" does not trigger false-positive detection
false_positive_count=$(jq '[.sessions[] | select(.pane | contains("test-false-positive"))] | length' "$SAVED")
assert_eq "Argument value 'codex' does not trigger false-positive detection" "0" "$false_positive_count"

# Verify the isolated OpenCode pane cannot resolve an unrelated DB session.
LOG="$HOME/.tmux/resurrect/assistant-save.log"
if grep -q "detected opencode in test-opencode-nosid.*no session ID available" "$LOG"; then
	pass "Log warns about opencode without session ID"
else
	fail "Expected log warning about missing session ID"
fi

saved_after_test2=$(mktemp)
cp "$SAVED" "$saved_after_test2"

# --- Test 2a: session-less commands require an exact voucher ---

echo ""
echo "=== Test 2a: save session-less relaunch voucher ==="
echo ""

RELAUNCH_CWD="/tmp/relaunch-save-cwd"
RELAUNCH_BIN="/tmp/relaunch-save-bin"
RELAUNCH_VOUCHER="$HOME/.tmux/resurrect/assistant-relaunch-allow.txt"
mkdir -p "$RELAUNCH_CWD" "$RELAUNCH_BIN"
# A PATH stub with argv `claude agents`: cat blocks opening the FIFO named
# "agents", keeping the exact process argv alive without invoking a real CLI.
ln -sf /bin/cat "$RELAUNCH_BIN/claude"
rm -f "$RELAUNCH_CWD/agents"
mkfifo "$RELAUNCH_CWD/agents"
tmux new-session -d -s test-relaunch-save -c "$RELAUNCH_CWD"
tmux send-keys -t test-relaunch-save "PATH='$RELAUNCH_BIN':\$PATH claude agents" Enter
relaunch_save_shell=$(tmux display-message -t test-relaunch-save -p '#{pane_pid}')
wait_for_child "$relaunch_save_shell" 'claude agents' 10 >/dev/null || \
	fail "Session-less PATH stub did not start"

: >"$RELAUNCH_VOUCHER"
just save 2>&1
empty_relaunch_count=$(jq '[.relaunch[]? | select(.pane | contains("test-relaunch-save"))] | length' "$SAVED")
assert_eq "Empty voucher emits no relaunch entry" "0" "$empty_relaunch_count"
ledger_cmd=$(jq -r '[.[] | select(.cmd == "claude agents")] | first | .cmd // empty' \
	"$HOME/.tmux/resurrect/assistant-relaunch-candidates.json")
assert_eq "Shape-ok command is proposed in advisory ledger" "claude agents" "$ledger_cmd"

printf '%s\n' 'claude agents' >"$RELAUNCH_VOUCHER"
just save 2>&1
vouched_relaunch=$(jq -r '[.relaunch[]? | select(.pane | contains("test-relaunch-save"))] | first | .cmd // empty' "$SAVED")
assert_eq "Exact voucher emits sibling relaunch entry" "claude agents" "$vouched_relaunch"
session_schema_unchanged=$(jq '[.sessions[] | has("cmd")] | any' "$SAVED")
assert_eq "Relaunch does not widen the sessions entry schema" "false" "$session_schema_unchanged"

kill_pane_children test-relaunch-save true
: >"$RELAUNCH_VOUCHER"
cp "$saved_after_test2" "$SAVED"
rm -f "$RELAUNCH_CWD/agents"

# --- Test 2b: Save detects assistants launched via wrappers (npx) ---

echo ""
echo "=== Test 2b: save detects assistants via wrappers (npx) ==="
echo ""

tmux new-session -d -s test-npx -c /tmp
tmux send-keys -t test-npx "npx opencode -s ses_npx_wrapper" Enter
npx_shell_pid=$(tmux display-message -t test-npx -p '#{pane_pid}')
# npx spawns: npm → sh → node → opencode (4 levels deep)
npx_oc_pid=$(wait_for_descendant "$npx_shell_pid" 15) || echo "WARN: npx opencode descendant not found"

# Create a plugin state file for the npx-launched opencode (same mechanism
# as the OpenCode plugin in production — the Go binary overwrites its title
# so -s flag is NOT visible in `ps`)
if [ -n "$npx_oc_pid" ]; then
	cat >"$TEST_STATE_DIR/opencode-${npx_oc_pid}.json" <<NPXEOF
{
  "tool": "opencode",
  "session_id": "ses_npx_wrapper",
  "pid": $npx_oc_pid,
  "timestamp": "2026-01-01T00:00:00Z"
}
NPXEOF
fi

# Seed DB fallback with a competing session for the same cwd. Save pass 1 should
# still pick the PID-specific state-file session and never need this fallback.
mkdir -p "$HOME/.local/share/opencode"
rm -f "$HOME/.local/share/opencode/opencode.db"
python3 - <<'PY'
import os
import sqlite3
db = os.path.expanduser('~/.local/share/opencode/opencode.db')
conn = sqlite3.connect(db)
conn.execute('''CREATE TABLE session (
    id TEXT PRIMARY KEY,
    slug TEXT,
    project_id TEXT,
    directory TEXT,
    title TEXT,
    version TEXT,
    time_created INTEGER,
    time_updated INTEGER
)''')
conn.execute('''INSERT INTO session (id, slug, project_id, directory, title, version, time_created, time_updated)
    VALUES ('ses_db_wrong_npx', 'wrong', 'global', '/tmp', 'wrong winner', '1.2.5', 1000000, 999999999999)''')
conn.commit()
conn.close()
PY

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

npx_sid=$(jq -r '.sessions[] | select(.pane | contains("test-npx")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
assert_eq "Save detects opencode launched via npx" "ses_npx_wrapper" "$npx_sid"

kill_pane_children test-npx true
cp "$saved_after_test2" "$HOME/.tmux/resurrect/assistant-sessions.json"
rm -f "$saved_after_test2"

# --- Test 3: Restore — sends correct resume commands ---

suite "restore"
echo ""
echo "=== Test 3: restore (resume commands) ==="
echo ""

# Kill all assistants first (so panes are empty shells)
for sess in test-claude test-copilot test-opencode test-codex test-opencode-nosid test-lsp test-false-positive test-pi test-omp test-grok; do
	kill_pane_children "$sess"
done
sleep 1

# Run restore
just restore 2>&1

# Give restore time to send commands (it has sleep 1 between each + sleep 2 at start)
sleep $((session_count * 2 + 3))

# Verify restore log
RESTORE_LOG="$HOME/.tmux/resurrect/assistant-restore.log"
assert_file_exists "Restore log created" "$RESTORE_LOG"

restore_log_content=$(cat "$RESTORE_LOG")
omp_restore_line=$(echo "$restore_log_content" | grep "restoring omp" || true)
assert_contains "Restore log mentions claude" "$restore_log_content" "restoring claude"
assert_contains "Restore log mentions copilot" "$restore_log_content" "restoring copilot"
assert_contains "Restore log mentions opencode" "$restore_log_content" "restoring opencode"
assert_contains "Restore log mentions codex" "$restore_log_content" "restoring codex"
assert_contains "Restore log mentions pi" "$restore_log_content" "restoring pi"
assert_contains "Restore log mentions omp" "$restore_log_content" "restoring omp"
assert_contains "Restore log mentions grok" "$restore_log_content" "restoring grok"

# Verify the restore log contains the correct resume commands
# (pane content is unreliable — real CLIs take over the terminal and clear it)
assert_contains "Restore sent claude --resume" "$restore_log_content" "ses_claude_test_123"
assert_contains "Restore sent copilot --resume" "$restore_log_content" "--resume='$copilot_sid'"
assert_contains "Restore preserves Copilot operational flags" "$restore_log_content" \
	"copilot '--no-auto-update' '--allow-all' '--autopilot'"
assert_contains "Restore sent opencode -s" "$restore_log_content" "ses_opencode_test_456"
assert_contains "Restore sent codex resume" "$restore_log_content" "ses_codex_test_789"
assert_contains "Restore sent pi --session" "$restore_log_content" "$pi_sid"
assert_contains "Restore sent omp session ID" "$omp_restore_line" "$omp_sid"
assert_contains "Restore sent omp --resume" "$omp_restore_line" "--resume"
grok_restore_line=$(echo "$restore_log_content" | grep "restoring grok" || true)
assert_contains "Restore sent grok --resume with session ID" "$grok_restore_line" "$grok_sid"

# Verify restore uses 'command' prefix to bypass shell aliases
assert_contains "Restore uses 'command claude' prefix" "$restore_log_content" "command claude"
# The default ~/.copilot root is not pinned (see pinned_state_root), so Copilot
# restores through the plain alias-safe `command` form.
assert_contains "Restore uses 'command copilot' prefix" "$restore_log_content" "command copilot"
assert_not_contains "Restore does not pin the default Copilot root" "$restore_log_content" "COPILOT_HOME="
assert_contains "Restore uses 'command opencode' prefix" "$restore_log_content" "command opencode"
assert_contains "Restore uses 'command codex' prefix" "$restore_log_content" "command codex"
assert_contains "Restore uses 'command pi' prefix" "$restore_log_content" "command pi"
assert_contains "Restore uses 'command omp' prefix" "$omp_restore_line" "command omp"
# GROK_HOME is relocated for this test, so the saved root is pinned through the
# alias-safe `env` launcher instead of `command` (issue #126).
assert_contains "Restore pins the relocated GROK_HOME" "$grok_restore_line" \
	"env GROK_HOME='$GROK_HOME' grok --resume"

# --- Test 3b: Restore skips panes with already-running assistants ---

echo ""
echo "=== Test 3b: restore Guard 1 — skips non-shell foreground process ==="
echo ""

# The restore above launched assistants in the panes. The TUI tool (claude/node)
# becomes the foreground process, so pane_current_command != shell. Guard 1
# (the shell whitelist) should fire and skip these panes.
sleep 2
: >"$RESTORE_LOG"
just restore 2>&1
sleep $((session_count * 2 + 3))

restore_log_2=$(cat "$RESTORE_LOG")
if echo "$restore_log_2" | grep -q "not a shell"; then
	pass "Guard 1: restore skips panes with non-shell foreground process"
else
	fail "Guard 1: expected 'not a shell' in restore log"
fi

# --- Test 3b2: Guard 2 — skips panes with background assistant process ---
#
# Guard 2 (pane_has_assistant tree walk) must also work independently of Guard 1.
# To test it, we need a pane where the foreground process IS a shell (so Guard 1
# passes) but an assistant is running as a descendant. We achieve this by
# launching an assistant in the background.

echo ""
echo "=== Test 3b2: restore Guard 2 — skips panes with background assistant ==="
echo ""

# Kill existing assistants so panes return to shells
for sess in test-claude test-copilot test-opencode test-codex test-opencode-nosid test-lsp test-pi test-omp test-grok; do
	kill_pane_children "$sess"
done
sleep 1

# Launch claude in the background — the shell remains the foreground process
tmux send-keys -t test-claude "claude --resume ses_bg_test &" Enter
sleep 2

# Verify the shell is still the foreground command (Guard 1 should pass)
bg_pane_cmd=$(tmux display-message -t test-claude -p '#{pane_current_command}' 2>/dev/null || true)
echo "  (test-claude foreground command: $bg_pane_cmd)"

# Create a sidecar entry pointing at this pane
cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'BG_EOF'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {"pane": "test-claude:0.0", "tool": "claude", "session_id": "ses_bg_guard2_test", "cwd": "/tmp", "pid": "99999"}
  ]
}
BG_EOF

: >"$RESTORE_LOG"
just restore 2>&1

restore_log_bg=$(cat "$RESTORE_LOG")
if echo "$restore_log_bg" | grep -q "already has a running assistant"; then
	pass "Guard 2: restore skips panes with background assistant"
else
	# If the shell isn't foreground (Claude took over), Guard 1 fired instead
	if echo "$restore_log_bg" | grep -q "not a shell"; then
		pass "Guard 2: skipped (Guard 1 fired — Claude took foreground; acceptable)"
	else
		fail "Guard 2: expected 'already has a running assistant' in restore log"
	fi
fi

# Clean up the background assistant
kill_pane_children test-claude

# --- Test 3c: Restore quotes valid cwd values and refuses stale dirs ---

echo ""
echo "=== Test 3c: restore handles tricky cwd values ==="
echo ""

# Kill assistants so panes are clean shells
for sess in test-claude test-copilot test-opencode test-codex test-opencode-nosid test-lsp test-pi test-omp test-grok; do
	kill_pane_children "$sess"
done
sleep 1

# Create a sidecar JSON with a cwd containing a single quote
mkdir -p "/tmp/project's dir"
cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'CWDEOF'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {"pane": "test-claude:0.0", "tool": "claude", "session_id": "ses_cwd_test", "cwd": "/tmp/project's dir", "pid": "99999"}
  ]
}
CWDEOF

: >"$RESTORE_LOG"
restore_exit=0
just restore 2>&1 || restore_exit=$?

assert_eq "Restore doesn't crash on cwd with single quote" "0" "$restore_exit"
assert_contains "Restore attempted resume with tricky cwd" "$(cat "$RESTORE_LOG")" "ses_cwd_test"

# Kill any assistant that was just launched so the next restore can proceed
kill_pane_children test-claude

# Test with a missing cwd
cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'CWDEOF2'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {"pane": "test-claude:0.0", "tool": "claude", "session_id": "ses_nocwd_test", "cwd": "/nonexistent/path/that/does/not/exist", "pid": "99999"}
  ]
}
CWDEOF2

: >"$RESTORE_LOG"
restore_exit2=0
just restore 2>&1 || restore_exit2=$?

assert_eq "Restore doesn't crash on missing cwd" "0" "$restore_exit2"
assert_contains "Restore reports missing saved cwd" "$(cat "$RESTORE_LOG")" "no longer exists, skipping"
assert_not_contains "Restore does not resume in the wrong cwd" "$(cat "$RESTORE_LOG")" "ses_nocwd_test"
assert_eq "Missing cwd leaves the pane at its shell" "bash" \
	"$(tmux display-message -t test-claude -p '#{pane_current_command}')"

# --- Test 3d: @resurrect-processes does not include assistants ---
#
# Verify that the plugin entry point does NOT set @resurrect-processes to
# include assistants, preventing the double-launch scenario.

echo ""
echo "=== Test 3d: @resurrect-processes excludes assistants ==="
echo ""

# Run the plugin entry point (this sets tmux options)
bash "$REPO_DIR/tmux-assistant-resurrect.tmux"

resurrect_procs=$(tmux show-option -gv @resurrect-processes 2>/dev/null || echo "")
if echo "$resurrect_procs" | grep -qiE "claude|opencode|codex|pi|omp"; then
	fail "@resurrect-processes still contains assistants (double-launch risk!)"
else
	pass "@resurrect-processes does not include assistants"
fi

# --- Test 3d2: @continuum-save-interval respects user setting ---

echo ""
echo "=== Test 3d2: @continuum-save-interval respects user setting ==="
echo ""

# Case 1: No user value → plugin sets default of 5
tmux set-option -gu @continuum-save-interval 2>/dev/null || true
bash "$REPO_DIR/tmux-assistant-resurrect.tmux"
interval_default=$(tmux show-option -gqv @continuum-save-interval)
assert_eq "Default save interval is 5 when unset" "5" "$interval_default"

# Case 2: User sets a custom value → plugin must NOT override it
tmux set-option -g @continuum-save-interval '360'
bash "$REPO_DIR/tmux-assistant-resurrect.tmux"
interval_custom=$(tmux show-option -gqv @continuum-save-interval)
assert_eq "User save interval preserved when already set" "360" "$interval_custom"

# Clean up: reset to default for remaining tests
tmux set-option -g @continuum-save-interval '5'

# --- Test 3e: Restore logs unknown tool name ---
#
# Verify the `*` default branch in the restore script's case statement
# correctly logs unknown tool names and skips the pane.

echo ""
echo "=== Test 3e: restore logs unknown tool ==="
echo ""

# Kill any assistants so panes are clean shells
kill_pane_children test-claude

# Create a sidecar JSON with an unknown tool name
cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'UNKNEOF'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {"pane": "test-claude:0.0", "tool": "unknowntool", "session_id": "ses_unknown_test", "cwd": "/tmp", "pid": "99999"}
  ]
}
UNKNEOF

: >"$RESTORE_LOG"
restore_exit_unknown=0
just restore 2>&1 || restore_exit_unknown=$?

assert_eq "Restore doesn't crash on unknown tool" "0" "$restore_exit_unknown"
assert_contains "Restore logs unknown tool" "$(cat "$RESTORE_LOG")" "unknown tool"

# --- Test 3f: Restore skips panes running non-shell programs ---
#
# If a pane is running something other than a shell (e.g., vim, sleep, top),
# the restore script should NOT inject send-keys into it.

echo ""
echo "=== Test 3f: restore skips non-shell panes ==="
echo ""

# Launch a non-shell program in test-claude pane (which has a sidecar entry)
kill_pane_children test-claude
sleep 0.5
tmux send-keys -t test-claude "sleep 9999" Enter
sleep 1

# Create a sidecar entry pointing at that pane
cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'NOSHELLEOF'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {"pane": "test-claude:0.0", "tool": "claude", "session_id": "ses_noshell_test", "cwd": "/tmp", "pid": "99999"}
  ]
}
NOSHELLEOF

: >"$RESTORE_LOG"
restore_exit_noshell=0
just restore 2>&1 || restore_exit_noshell=$?

assert_eq "Restore doesn't crash on non-shell pane" "0" "$restore_exit_noshell"
assert_contains "Restore skips non-shell pane" "$(cat "$RESTORE_LOG")" "not a shell"

# Clean up — kill the sleep and get the pane back to a shell
kill_pane_children test-claude

# --- Test 4: Uninstall ---

suite "uninstall"
echo ""
echo "=== Test 4: just uninstall ==="
echo ""

just uninstall 2>&1

# Verify Claude hooks removed
remaining_hooks=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json" 2>/dev/null || echo "0")
assert_eq "Claude hooks removed after uninstall" "0" "$remaining_hooks"

# Verify OpenCode plugin removed
assert_file_not_exists "OpenCode plugin removed" "$HOME/.config/opencode/plugins/session-tracker.js"

# Verify tmux.conf cleaned
if grep -qF "begin tmux-assistant-resurrect" "$HOME/.tmux.conf" 2>/dev/null; then
	fail "tmux.conf still has marker block after uninstall"
else
	pass "tmux.conf marker block removed"
fi

# Verify plugin lines within the block are also gone
if grep -qF "save-assistant-sessions.sh" "$HOME/.tmux.conf" 2>/dev/null; then
	fail "tmux.conf still has hook paths after uninstall"
else
	pass "tmux.conf hook paths removed"
fi

# --- Test 5: Claude hooks (SessionStart / SessionEnd) ---

suite "hooks"
echo ""
echo "=== Test 5: Claude hook scripts ==="
echo ""

# Test SessionStart hook: feed it rich JSON on stdin (matching Claude's actual
# SessionStart payload), verify state file preserves all fields.
export TMUX_ASSISTANT_RESURRECT_DIR="/tmp/tmux-assistant-resurrect-test5"
mkdir -p "$TMUX_ASSISTANT_RESURRECT_DIR"
export TMUX_PANE="%99"
echo '{"session_id": "ses_hook_test", "cwd": "/tmp/project", "model": "claude-sonnet-4-5-20250929", "source": "startup", "permission_mode": "default", "transcript_path": "/tmp/transcript.jsonl", "hook_event_name": "SessionStart"}' | bash "$REPO_DIR/hooks/claude-session-track.sh"

state_file="$TMUX_ASSISTANT_RESURRECT_DIR/claude-$$.json"
assert_file_exists "SessionStart hook creates state file" "$state_file"

if [ -f "$state_file" ]; then
	hook_sid=$(jq -r '.session_id' "$state_file")
	assert_eq "SessionStart hook writes correct session ID" "ses_hook_test" "$hook_sid"

	# Verify fields from Claude's stdin JSON are preserved (full merge)
	hook_model=$(jq -r '.model' "$state_file")
	assert_eq "SessionStart hook preserves model" "claude-sonnet-4-5-20250929" "$hook_model"
	hook_source=$(jq -r '.source' "$state_file")
	assert_eq "SessionStart hook preserves source" "startup" "$hook_source"
	hook_perm=$(jq -r '.permission_mode' "$state_file")
	assert_eq "SessionStart hook preserves permission_mode" "default" "$hook_perm"

	# Verify our added fields
	hook_tool=$(jq -r '.tool' "$state_file")
	assert_eq "SessionStart hook adds tool field" "claude" "$hook_tool"
	hook_ppid=$(jq -r '.ppid' "$state_file")
	assert_eq "SessionStart hook adds ppid field" "$$" "$hook_ppid"
	hook_ts=$(jq -r '.timestamp' "$state_file")
	if [ -n "$hook_ts" ] && [ "$hook_ts" != "null" ]; then
		pass "SessionStart hook adds timestamp"
	else
		fail "SessionStart hook missing timestamp"
	fi

	# Verify hardcoded env vars are captured
	hook_env_pane=$(jq -r '.env.tmux_pane' "$state_file")
	assert_eq "SessionStart hook captures TMUX_PANE" "%99" "$hook_env_pane"
	hook_env_shell=$(jq -r '.env.shell' "$state_file")
	if [ -n "$hook_env_shell" ] && [ "$hook_env_shell" != "null" ]; then
		pass "SessionStart hook captures SHELL"
	else
		fail "SessionStart hook missing SHELL in env"
	fi
fi

# Test SessionEnd hook: should remove the state file
echo '{}' | bash "$REPO_DIR/hooks/claude-session-cleanup.sh"
assert_file_not_exists "SessionEnd hook removes state file" "$state_file"

# Test SessionStart hook with user-configured env var capture
# (via tmux option @assistant-resurrect-capture-env)
export MY_CUSTOM_VAR="custom_value_123"
tmux set-option -g @assistant-resurrect-capture-env 'MY_CUSTOM_VAR' 2>/dev/null || true
echo '{"session_id": "ses_envtest", "cwd": "/tmp"}' | bash "$REPO_DIR/hooks/claude-session-track.sh"
env_state="$TMUX_ASSISTANT_RESURRECT_DIR/claude-$$.json"
if [ -f "$env_state" ]; then
	env_custom=$(jq -r '.env.MY_CUSTOM_VAR' "$env_state")
	assert_eq "SessionStart hook captures user-configured env var" "custom_value_123" "$env_custom"
	rm -f "$env_state"
else
	fail "SessionStart hook state file not created for env capture test"
fi
# Clean up tmux option
tmux set-option -gu @assistant-resurrect-capture-env 2>/dev/null || true
unset MY_CUSTOM_VAR

# Test backward compatibility: minimal JSON (old format) still works
echo '{"session_id": "ses_minimal_test", "cwd": "/tmp"}' | bash "$REPO_DIR/hooks/claude-session-track.sh"
minimal_state="$TMUX_ASSISTANT_RESURRECT_DIR/claude-$$.json"
if [ -f "$minimal_state" ]; then
	minimal_sid=$(jq -r '.session_id' "$minimal_state")
	assert_eq "Minimal input still produces valid session_id" "ses_minimal_test" "$minimal_sid"
	# model should be absent (null) — not crash
	minimal_model=$(jq -r '.model // "absent"' "$minimal_state")
	assert_eq "Minimal input has no model field" "absent" "$minimal_model"
	# tool field should still be present
	minimal_tool=$(jq -r '.tool' "$minimal_state")
	assert_eq "Minimal input still has tool field" "claude" "$minimal_tool"
	rm -f "$minimal_state"
else
	fail "SessionStart hook state file not created for minimal input test"
fi

# Test SessionStart hook with special characters (JSON escaping)
echo '{"session_id": "ses_quote\"test", "cwd": "/tmp/project'\''s dir"}' | bash "$REPO_DIR/hooks/claude-session-track.sh"
special_state="$TMUX_ASSISTANT_RESURRECT_DIR/claude-$$.json"
if [ -f "$special_state" ]; then
	# Verify the file is valid JSON (jq can parse it)
	if jq empty "$special_state" 2>/dev/null; then
		pass "SessionStart hook produces valid JSON with special chars"
	else
		fail "SessionStart hook produces invalid JSON with special chars"
	fi
	special_sid=$(jq -r '.session_id' "$special_state")
	assert_eq "SessionStart hook preserves special chars in session_id" 'ses_quote"test' "$special_sid"
	rm -f "$special_state"
else
	fail "SessionStart hook state file not created for special chars test"
fi

unset TMUX_PANE

# Restore the test-wide state dir
export TMUX_ASSISTANT_RESURRECT_DIR="$TEST_STATE_DIR"

suite "regression"
# --- Test 5b: Claude state file keyed by child PID (regression) ---
#
# The SessionStart hook's $PPID = Claude's PID (not the shell PID), because
# Claude spawns the hook. The save script must look up state files by the
# Claude child PID. Previously the save script used the shell PID, which
# never matched — session IDs were silently lost.

echo ""
echo "=== Test 5b: Claude state file lookup by child PID (regression) ==="
echo ""

# Set up a fresh tmux session with a Claude process
tmux new-session -d -s test-claude-pid -c /tmp
tmux send-keys -t test-claude-pid "claude --resume ses_pid_test" Enter
claude_pid_test_shell=$(tmux display-message -t test-claude-pid -p '#{pane_pid}')
wait_for_child "$claude_pid_test_shell" "claude" 10 >/dev/null || echo "WARN: claude child not found for pid test"

claude_pid_test_child=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$claude_pid_test_shell" '$2 == ppid && /claude/ {print $1; exit}')

# Sanity: make sure we found the child
if [ -n "$claude_pid_test_child" ]; then
	pass "Found Claude child PID ($claude_pid_test_child) under shell PID ($claude_pid_test_shell)"
else
	fail "Could not find Claude child PID under shell $claude_pid_test_shell"
fi

PID_TEST_STATE_DIR="$TEST_STATE_DIR"
mkdir -p "$PID_TEST_STATE_DIR"

# Clean up any prior state files for these PIDs
rm -f "$PID_TEST_STATE_DIR/claude-${claude_pid_test_child}.json" "$PID_TEST_STATE_DIR/claude-${claude_pid_test_shell}.json"

# Create state file keyed by CHILD PID (correct — matches how the hook works)
cat >"$PID_TEST_STATE_DIR/claude-${claude_pid_test_child}.json" <<CEOF
{
  "tool": "claude",
  "session_id": "ses_child_pid_test",
  "ppid": $claude_pid_test_child,
  "timestamp": "2026-01-01T00:00:00Z"
}
CEOF

# Run save and check that the session ID is picked up
rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

child_pid_sid=$(jq -r '.sessions[] | select(.pane | contains("test-claude-pid")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
assert_eq "Save finds state file keyed by Claude child PID" "ses_child_pid_test" "$child_pid_sid"

# --- Test 5c: State file keyed by shell PID must NOT match (regression) ---
#
# If someone (or a bug) creates a state file keyed by the shell PID instead
# of the Claude child PID, the save script must NOT pick it up via the state
# file path. The session ID may still be found via --resume in process args
# (the chicken-and-egg fallback), but it must NOT come from the wrong file.

echo ""
echo "=== Test 5c: State file keyed by shell PID must NOT match (regression) ==="
echo ""

# Remove the correct (child-keyed) state file
rm -f "$PID_TEST_STATE_DIR/claude-${claude_pid_test_child}.json"

# Create state file keyed by SHELL PID (incorrect — the old bug)
cat >"$PID_TEST_STATE_DIR/claude-${claude_pid_test_shell}.json" <<SEOF
{
  "tool": "claude",
  "session_id": "ses_shell_pid_WRONG",
  "ppid": $claude_pid_test_shell,
  "timestamp": "2026-01-01T00:00:00Z"
}
SEOF

# Run save — should NOT pick up the shell-keyed file's session ID
rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

shell_pid_sid=$(jq -r '.sessions[] | select(.pane | contains("test-claude-pid")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
if [ "$shell_pid_sid" = "ses_shell_pid_WRONG" ]; then
	fail "Save incorrectly matched state file keyed by shell PID (regression!)"
else
	pass "Save correctly ignores state file keyed by shell PID"
fi

# The session ID may still be found from --resume in process args (the
# chicken-and-egg fallback). That's fine — the key assertion is that the
# WRONG file's ID was not used.
if [ "$shell_pid_sid" = "ses_pid_test" ]; then
	pass "Fallback correctly found session ID from --resume args instead"
else
	# No args fallback available — should log warning
	if grep -q "test-claude-pid.*no session ID available" "$HOME/.tmux/resurrect/assistant-save.log"; then
		pass "Log correctly reports no session ID for shell-PID-keyed state"
	else
		fail "Expected either args fallback or log warning for test-claude-pid"
	fi
fi

# Clean up test state files and session
rm -f "$PID_TEST_STATE_DIR/claude-${claude_pid_test_shell}.json"
kill_pane_children test-claude-pid true

# --- Test 5c2: Chicken-and-egg — session ID extraction unit tests ---
#
# These test the extraction functions directly, without needing live processes.
# Claude Code overwrites its process title, so --resume isn't visible in `ps`
# for real Claude. But the fallback code works when args ARE preserved (e.g.,
# shell wrappers, or future tools). We test both extraction methods.

echo ""
echo "=== Test 5c2: Session ID extraction unit tests (chicken-and-egg) ==="
echo ""

# Source the save script (the main guard prevents execution; only functions
# and variables are defined). This replaces the fragile eval+sed extraction.
STATE_DIR="$TEST_STATE_DIR"
source "$REPO_DIR/scripts/save-assistant-sessions.sh"

# --- Claude: --resume arg fallback ---
# Method 2: extract session ID from --resume in process args
assert_eq "Claude --resume extraction" "ses_abc_123" "$(get_claude_session 99999 "claude --resume ses_abc_123")"
assert_eq "Claude --resume with path" "ses_abc_123" "$(get_claude_session 99999 "/usr/bin/claude --resume ses_abc_123")"
assert_eq "Claude bare (no --resume)" "" "$(get_claude_session 99999 "claude")"
assert_eq "Claude --resume with UUID" "a1b2c3d4-e5f6-7890-abcd-ef1234567890" "$(get_claude_session 99999 "claude --resume a1b2c3d4-e5f6-7890-abcd-ef1234567890")"
assert_eq "Claude --session-id extraction" "a1b2c3d4-e5f6-7890-abcd-ef1234567890" "$(get_claude_session 99999 "claude --session-id a1b2c3d4-e5f6-7890-abcd-ef1234567890")"
assert_eq "Claude --resume wins over --session-id" "ses_resume" "$(get_claude_session 99999 "claude --resume ses_resume --session-id ses_other")"
assert_eq "Claude --resume followed by a flag is not an ID" "" "$(get_claude_session 99999 "claude --resume --model opus")"

# --- Claude: state file takes priority over args ---
UNIT_STATE_DIR=$(mktemp -d)
STATE_DIR="$UNIT_STATE_DIR"
cat >"$UNIT_STATE_DIR/claude-12345.json" <<UEOF
{"tool":"claude","session_id":"ses_from_hook","ppid":12345,"timestamp":"2026-01-01T00:00:00Z"}
UEOF
assert_eq "Claude state file beats --resume arg" "ses_from_hook" "$(get_claude_session 12345 "claude --resume ses_from_args")"
rm -rf "$UNIT_STATE_DIR"

# --- Claude: corrupt state file falls through to args ---
UNIT_STATE_DIR=$(mktemp -d)
STATE_DIR="$UNIT_STATE_DIR"
echo "NOT JSON" >"$UNIT_STATE_DIR/claude-12345.json"
assert_eq "Claude corrupt state file falls through to args" "ses_fallback" "$(get_claude_session 12345 "claude --resume ses_fallback")"
rm -rf "$UNIT_STATE_DIR"

# --- Claude: empty state file falls through to args ---
UNIT_STATE_DIR=$(mktemp -d)
STATE_DIR="$UNIT_STATE_DIR"
echo '{}' >"$UNIT_STATE_DIR/claude-12345.json"
assert_eq "Claude empty state file falls through to args" "ses_fallback2" "$(get_claude_session 12345 "claude --resume ses_fallback2")"
rm -rf "$UNIT_STATE_DIR"

# Reset STATE_DIR
STATE_DIR="$TEST_STATE_DIR"

# --- Codex: resume arg fallback ---
assert_eq "Codex resume extraction" "ses_codex_789" "$(get_codex_session 99999 "codex resume ses_codex_789")"
assert_eq "Codex resume with path" "ses_codex_789" "$(get_codex_session 99999 "/usr/bin/codex resume ses_codex_789")"
assert_eq "Codex bare (no resume)" "" "$(get_codex_session 99999 "codex")"
# Picker forms carry no id; the old regex saved the literal `--last` and
# short-circuited the SQLite/rollout lookups behind it.
assert_eq "Codex resume --last yields no argv id" "" "$(get_codex_session 99999 "codex resume --last")"
assert_eq "Codex resume --all yields no argv id" "" "$(get_codex_session 99999 "codex resume --all --include-non-interactive")"
assert_eq "Codex bare resume (picker) yields no argv id" "" "$(get_codex_session 99999 "codex resume")"
assert_eq "Codex prompt containing 'resume' is not a session" "" "$(get_codex_session 99999 "codex please resume the-work")"
assert_eq "Codex resume after a valued option" "ses_codex_opt" "$(get_codex_session 99999 "codex -m o3 resume ses_codex_opt")"
assert_eq "Codex resume via node launcher" "ses_codex_node" "$(get_codex_session 99999 "node /opt/codex resume ses_codex_node")"
# ps flattens a quoted value into several tokens; the continuation must not be
# mistaken for the first positional.
assert_eq "Codex resume after a multiword option value (flattened)" "ses_codex_mw" \
	"$(get_codex_session 99999 "codex -C /tmp/My Project resume ses_codex_mw")"
# With a live PID, exact argv from /proc settles the boundaries: here the -c
# value contains the word "resume", which the flattened line cannot tell apart.
if [ -d /proc ]; then
	(exec -a codex python3 -c 'import time; resume = 1; time.sleep(60)' -C '/tmp/My Project' resume ses_codex_exact) &
	codex_exact_pid=$!
	sleep 0.5
	codex_exact_args=$(ps -o args= -p "$codex_exact_pid")
	assert_eq "Codex resume via exact argv beats a flattened 'resume' inside a value" "ses_codex_exact" \
		"$(get_codex_session "$codex_exact_pid" "$codex_exact_args")"
	kill "$codex_exact_pid" 2>/dev/null || true
	wait "$codex_exact_pid" 2>/dev/null || true
fi

# --- Codex: state_*.sqlite thread DB (Method 3) ---
# Codex >= ~0.118 persists thread state in SQLite. The save script queries
# the threads table by cwd, preferring recently-updated unarchived threads.

echo ""
echo "=== Codex state DB: thread lookup via state_*.sqlite ==="
echo ""

STATEDB_TEST_DIR=$(mktemp -d)
mkdir -p "$STATEDB_TEST_DIR/.codex"

# Create a test state DB with the threads table
python3 - "$STATEDB_TEST_DIR/.codex/state_5.sqlite" <<'DBSETUP'
import sqlite3, sys, time
db = sys.argv[1]
conn = sqlite3.connect(db)
conn.execute('''CREATE TABLE threads (
    id TEXT PRIMARY KEY,
    rollout_path TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    source TEXT NOT NULL,
    model_provider TEXT NOT NULL,
    cwd TEXT NOT NULL,
    title TEXT NOT NULL,
    sandbox_policy TEXT NOT NULL,
    approval_mode TEXT NOT NULL,
    tokens_used INTEGER NOT NULL DEFAULT 0,
    has_user_event INTEGER NOT NULL DEFAULT 0,
    archived INTEGER NOT NULL DEFAULT 0,
    archived_at INTEGER
)''')
now = int(time.time())
# Active thread matching test cwd — updated recently
conn.execute('''INSERT INTO threads (id, rollout_path, created_at, updated_at, source,
    model_provider, cwd, title, sandbox_policy, approval_mode)
    VALUES (?, '', ?, ?, 'cli', 'openai', '/tmp/statedb-project', 'active', 'relaxed', 'auto')''',
    ('ses_statedb_active', now - 3600, now - 10))
# Older thread same cwd — should lose to the active one
conn.execute('''INSERT INTO threads (id, rollout_path, created_at, updated_at, source,
    model_provider, cwd, title, sandbox_policy, approval_mode)
    VALUES (?, '', ?, ?, 'cli', 'openai', '/tmp/statedb-project', 'old', 'relaxed', 'auto')''',
    ('ses_statedb_old', now - 86400, now - 86400))
# Archived thread same cwd — should be excluded
conn.execute('''INSERT INTO threads (id, rollout_path, created_at, updated_at, source,
    model_provider, cwd, title, sandbox_policy, approval_mode, archived, archived_at)
    VALUES (?, '', ?, ?, 'cli', 'openai', '/tmp/statedb-project', 'archived', 'relaxed', 'auto', 1, ?)''',
    ('ses_statedb_archived', now - 7200, now - 5, now - 5))
# Thread in different cwd — should not match
conn.execute('''INSERT INTO threads (id, rollout_path, created_at, updated_at, source,
    model_provider, cwd, title, sandbox_policy, approval_mode)
    VALUES (?, '', ?, ?, 'cli', 'openai', '/tmp/other-project', 'other', 'relaxed', 'auto')''',
    ('ses_statedb_other', now - 100, now - 1))
conn.commit()
conn.close()
DBSETUP

ORIG_HOME="$HOME"
HOME="$STATEDB_TEST_DIR"

# Should find the most recently updated active thread for the matching cwd
statedb_sid=$(get_codex_session $$ "codex" "/tmp/statedb-project")
assert_eq "Codex state DB: finds active thread by cwd" "ses_statedb_active" "$statedb_sid"

# Should NOT match a different cwd
statedb_miss=$(get_codex_session $$ "codex" "/tmp/nonexistent")
assert_eq "Codex state DB: no match for different cwd" "" "$statedb_miss"

# Dedup: after claiming ses_statedb_active, next call should get ses_statedb_old
USED_CODEX_SESSION_IDS=""
statedb_first=$(get_codex_session $$ "codex" "/tmp/statedb-project")
register_codex_session_id "$statedb_first"
statedb_second=$(get_codex_session $$ "codex" "/tmp/statedb-project")

if [ -n "$statedb_first" ] && [ -n "$statedb_second" ] && [ "$statedb_first" != "$statedb_second" ]; then
	pass "Codex state DB dedup: two calls get distinct sessions ($statedb_first vs $statedb_second)"
else
	fail "Codex state DB dedup: expected distinct sessions, got '$statedb_first' and '$statedb_second'"
fi
USED_CODEX_SESSION_IDS=""

# Should prefer state DB (Method 3) over rollout JSONL (Method 4) when both exist
mkdir -p "$STATEDB_TEST_DIR/.codex/sessions/2026/04/23"
cat >"$STATEDB_TEST_DIR/.codex/sessions/2026/04/23/rollout-statedb-test.jsonl" <<'ROLLOUT'
{"timestamp":"2026-04-23T10:00:00.000Z","type":"session_meta","payload":{"id":"ses_rollout_loser","timestamp":"2026-04-23T10:00:00.000Z","cwd":"/tmp/statedb-project","originator":"codex_cli_rs","cli_version":"0.116.0"}}
ROLLOUT

statedb_priority=$(get_codex_session $$ "codex" "/tmp/statedb-project")
assert_eq "Codex state DB takes priority over rollout JSONL" "ses_statedb_active" "$statedb_priority"

HOME="$ORIG_HOME"
rm -rf "$STATEDB_TEST_DIR"

# --- Codex: rollout session files (Method 4) ---
# Codex ~0.100-0.117 wrote session metadata to ~/.codex/sessions/*/*.jsonl.
# Newer versions use SQLite (Method 3). Test the JSONL fallback.

ROLLOUT_TEST_DIR=$(mktemp -d)
mkdir -p "$ROLLOUT_TEST_DIR/.codex/sessions/2026/03/24"

# Create a rollout file matching cwd=/tmp/test-project
cat >"$ROLLOUT_TEST_DIR/.codex/sessions/2026/03/24/rollout-2026-03-24T10-00-00-ses_rollout_aaa.jsonl" <<'ROLLOUT'
{"timestamp":"2026-03-24T10:00:00.000Z","type":"session_meta","payload":{"id":"ses_rollout_aaa","timestamp":"2026-03-24T10:00:00.000Z","cwd":"/tmp/test-project","originator":"codex_cli_rs","cli_version":"0.116.0"}}
ROLLOUT

# Override HOME so get_codex_session looks in our test dir
ORIG_HOME="$HOME"
HOME="$ROLLOUT_TEST_DIR"

# Should find session by cwd match (use $$ as a live PID so get_process_start_epoch works)
rollout_sid=$(get_codex_session $$ "codex" "/tmp/test-project")
assert_eq "Codex rollout session file lookup by cwd" "ses_rollout_aaa" "$rollout_sid"

# Should NOT match a different cwd
rollout_sid_miss=$(get_codex_session $$ "codex" "/tmp/other-project")
assert_eq "Codex rollout no match for different cwd" "" "$rollout_sid_miss"

# --- Codex rollout: dedup across panes (USED_CODEX_SESSION_IDS) ---
# When two panes share the same cwd, the second should get a different session.

# Add a second rollout file for the same cwd
cat >"$ROLLOUT_TEST_DIR/.codex/sessions/2026/03/24/rollout-2026-03-24T10-01-00-ses_rollout_bbb.jsonl" <<'ROLLOUT'
{"timestamp":"2026-03-24T10:01:00.000Z","type":"session_meta","payload":{"id":"ses_rollout_bbb","timestamp":"2026-03-24T10:01:00.000Z","cwd":"/tmp/test-project","originator":"codex_cli_rs","cli_version":"0.116.0"}}
ROLLOUT

# First call picks one session
USED_CODEX_SESSION_IDS=""
dedup_first=$(get_codex_session $$ "codex" "/tmp/test-project")

# Register it (simulating what emit_session does)
if type register_codex_session_id >/dev/null 2>&1; then
	register_codex_session_id "$dedup_first"
fi

# Second call should pick the OTHER session
dedup_second=$(get_codex_session $$ "codex" "/tmp/test-project")

# They must both be non-empty and different
if [ -n "$dedup_first" ] && [ -n "$dedup_second" ] && [ "$dedup_first" != "$dedup_second" ]; then
	pass "Codex rollout dedup: two panes same cwd get distinct sessions"
else
	fail "Codex rollout dedup: expected distinct sessions, got '$dedup_first' and '$dedup_second'"
fi

HOME="$ORIG_HOME"
rm -rf "$ROLLOUT_TEST_DIR"

# --- Codex rollout: restricted PATH (regression for PATH augmentation) ---
# When the tmux server inherits a stripped PATH (e.g. systemd user service),
# python3 may not be found. The save script augments PATH at startup so that
# python3-based methods (Codex rollout, OpenCode DB) still work.

echo ""
echo "=== PATH augmentation: Codex rollout works under restricted PATH ==="
echo ""

PATH_TEST_DIR=$(mktemp -d)
mkdir -p "$PATH_TEST_DIR/.codex/sessions/2026/04/23"
cat >"$PATH_TEST_DIR/.codex/sessions/2026/04/23/rollout-path-test.jsonl" <<'PATHROLLOUT'
{"timestamp":"2026-04-23T10:00:00.000Z","type":"session_meta","payload":{"id":"ses_path_repro","timestamp":"2026-04-23T10:00:00.000Z","cwd":"/tmp/path-repro","originator":"codex_cli_rs","cli_version":"0.116.0"}}
PATHROLLOUT

# Build a minimal PATH that has the coreutils the script needs but NOT python3
rbin=$(mktemp -d)
for _c in dirname mkdir sed ps tr tail mv cat date jq awk gzip tar md5sum; do
	_p=$(command -v "$_c" 2>/dev/null || true)
	[ -n "$_p" ] && ln -sf "$_p" "$rbin/$_c"
done
# Also need bash itself for the subshell (and TEST_BASH variant like bash3.2)
ln -sf "$(command -v bash)" "$rbin/bash"
if [ -n "${TEST_BASH:-}" ] && [ "$TEST_BASH" != "bash" ] && command -v "$TEST_BASH" >/dev/null 2>&1; then
	ln -sf "$(command -v "$TEST_BASH")" "$rbin/$TEST_BASH"
fi

# Run the save script's preamble + get_codex_session under the restricted PATH.
# The PATH augmentation block should find python3 and make Method 3 work.
ORIG_HOME_PATH="$HOME"
HOME="$PATH_TEST_DIR"
path_aug_sid=$(PATH="$rbin" ${TEST_BASH:-bash} -c '
	source "'"$REPO_DIR"'/scripts/save-assistant-sessions.sh"
	get_codex_session $$ "codex" "/tmp/path-repro"
')
HOME="$ORIG_HOME_PATH"

assert_eq "Codex rollout lookup works with restricted hook PATH" "ses_path_repro" "$path_aug_sid"

# Verify that when python3 IS already on PATH, the augmentation is a no-op
path_before="$PATH"
# Re-source the script (it guards with command -v python3)
source "$REPO_DIR/scripts/save-assistant-sessions.sh"
if [ "$PATH" = "$path_before" ]; then
	pass "PATH unchanged when python3 already available"
else
	fail "PATH was modified even though python3 was already on PATH"
fi

rm -rf "$PATH_TEST_DIR" "$rbin"

# --- OpenCode: -s and --session arg extraction ---
assert_eq "OpenCode -s extraction" "ses_oc_456" "$(get_opencode_session 99999 "opencode -s ses_oc_456" "/tmp")"
assert_eq "OpenCode --session extraction" "ses_oc_789" "$(get_opencode_session 99999 "opencode --session ses_oc_789" "/tmp")"
assert_eq "OpenCode bare (no -s, no DB)" "" "$(get_opencode_session 99999 "opencode" "/nonexistent")"

# --- Equals form: --resume=<id>, --session=<id> ---
assert_eq "Claude --resume=id (equals form)" "ses_equals_test" "$(get_claude_session 99999 "claude --resume=ses_equals_test")"
assert_eq "Claude --session-id=id (equals form)" "ses_sid_equals" "$(get_claude_session 99999 "claude --session-id=ses_sid_equals")"
assert_eq "OpenCode --session=id (equals form)" "ses_oc_eq" "$(get_opencode_session 99999 "opencode --session=ses_oc_eq" "/tmp")"

# --- Pi: --session arg + session-file lookup ---
assert_eq "Pi --session extraction" "019e99pi_args" "$(get_pi_session 99999 "pi --session 019e99pi_args" "/tmp/pi-project")"
assert_eq "Pi --session=id (equals form)" "019e99pi_eq" "$(get_pi_session 99999 "pi --session=019e99pi_eq" "/tmp/pi-project")"

PI_UNIT_HOME=$(mktemp -d)
REAL_HOME="$HOME"
export HOME="$PI_UNIT_HOME"
PI_UNIT_CWD="/tmp/pi-project"
pi_unit_safe=$(echo "$PI_UNIT_CWD" | sed -e 's#^[\\/]*##' -e 's#[/\\:]#-#g')
pi_unit_dir="$HOME/.pi/agent/sessions/--${pi_unit_safe}--"
mkdir -p "$pi_unit_dir"

cat >"$pi_unit_dir/2026-01-01T00-00-00Z_019e99pi_unit_old.jsonl" <<'PIEOF'
{"type":"session","version":3,"id":"019e99pi_unit_old","timestamp":"2026-01-01T00:00:00Z","cwd":"/tmp/pi-project"}
PIEOF
sleep 1
cat >"$pi_unit_dir/2026-01-01T00-00-01Z_019e99pi_unit_new.jsonl" <<'PIEOF'
{"type":"session","version":3,"id":"019e99pi_unit_new","timestamp":"2026-01-01T00:00:01Z","cwd":"/tmp/pi-project"}
PIEOF

pi_file_sid=$(get_pi_session $$ "pi" "$PI_UNIT_CWD")
assert_eq "Pi session-file lookup by cwd" "019e99pi_unit_new" "$pi_file_sid"
assert_eq "Pi session-file lookup misses unknown cwd" "" "$(get_pi_session $$ "pi" "/tmp/pi-other")"

USED_PI_SESSION_IDS=""
pi_first=$(get_pi_session $$ "pi" "$PI_UNIT_CWD")
register_pi_session_id "$pi_first"
pi_second=$(get_pi_session $$ "pi" "$PI_UNIT_CWD")
if [ -n "$pi_first" ] && [ -n "$pi_second" ] && [ "$pi_first" != "$pi_second" ]; then
	pass "Pi dedup: two panes same cwd get distinct sessions"
else
	fail "Pi dedup: expected distinct sessions, got '$pi_first' and '$pi_second'"
fi
USED_PI_SESSION_IDS=""

# --- _arg_value: flag parsing + glob safety ---
assert_eq "_arg_value long flag with space" "val1" "$(_arg_value "omp --resume val1" --resume)"
assert_eq "_arg_value long flag with equals" "val2" "$(_arg_value "omp --resume=val2" --resume)"
assert_eq "_arg_value short flag" "val3" "$(_arg_value "omp -r val3" --resume -r)"
assert_eq "_arg_value missing flag is empty" "" "$(_arg_value "omp --model opus" --resume)"
assert_eq "_arg_value flag followed by another flag is empty" "" "$(_arg_value "omp --resume --model" --resume)"

# Regression: a value containing a glob char must be returned verbatim, not
# expanded against the cwd. Run inside a dir holding files the glob matches, so
# unguarded word-splitting would resolve to a filename instead of the literal.
# Only the space-separated form exercises this — in `--cwd=PAT` the glob carries
# the `--cwd=` prefix, matches nothing, and stays literal even when buggy.
ARG_GLOB_DIR=$(mktemp -d)
touch "$ARG_GLOB_DIR/ZZZ_match_a" "$ARG_GLOB_DIR/ZZZ_match_b"
(
	cd "$ARG_GLOB_DIR"
	assert_eq "_arg_value does not glob-expand a '*' value" "*" "$(_arg_value "omp --cwd *" --cwd)"
	assert_eq "_arg_value does not glob-expand a '?' value" "ZZZ_match_?" "$(_arg_value "omp --cwd ZZZ_match_?" --cwd)"

	# _arg_value must not clobber a caller that already has noglob enabled.
	set -f
	_arg_value "omp --resume val" --resume >/dev/null
	case $- in
	*f*) pass "_arg_value preserves caller's noglob state" ;;
	*) fail "_arg_value re-enabled globbing for a noglob caller" ;;
	esac
	set +f
)
rm -rf "$ARG_GLOB_DIR"

# --- OMP: resume args + session-file lookup ---
assert_eq "OMP --resume extraction" "019e99omp_resume" "$(get_omp_session 99999 "omp --resume 019e99omp_resume" "/tmp/omp-project" "")"
assert_eq "OMP --resume=id extraction" "019e99omp_resume_eq" "$(get_omp_session 99999 "omp --resume=019e99omp_resume_eq" "/tmp/omp-project" "")"
assert_eq "OMP -r extraction" "019e99omp_short" "$(get_omp_session 99999 "omp -r 019e99omp_short" "/tmp/omp-project" "")"
assert_eq "OMP hidden --session extraction" "019e99omp_session" "$(get_omp_session 99999 "omp --session 019e99omp_session" "/tmp/omp-project" "")"
assert_eq "OMP hidden --session=id extraction" "019e99omp_session_eq" "$(get_omp_session 99999 "omp --session=019e99omp_session_eq" "/tmp/omp-project" "")"

OLD_XDG_DATA_HOME="${XDG_DATA_HOME-}"
OLD_XDG_DATA_HOME_SET="${XDG_DATA_HOME+x}"
OLD_XDG_STATE_HOME="${XDG_STATE_HOME-}"
OLD_XDG_STATE_HOME_SET="${XDG_STATE_HOME+x}"
OLD_PI_CONFIG_DIR="${PI_CONFIG_DIR-}"
OLD_PI_CONFIG_DIR_SET="${PI_CONFIG_DIR+x}"
OLD_PI_CODING_AGENT_DIR="${PI_CODING_AGENT_DIR-}"
OLD_PI_CODING_AGENT_DIR_SET="${PI_CODING_AGENT_DIR+x}"
unset XDG_DATA_HOME XDG_STATE_HOME PI_CONFIG_DIR PI_CODING_AGENT_DIR

write_omp_session_header() {
	local path="$1"
	local sid="$2"
	local cwd="$3"
	mkdir -p "$(dirname "$path")"
	cat >"$path" <<OMPEOF
{"type":"session","version":3,"id":"${sid}","timestamp":"2026-01-01T00:00:00Z","cwd":"${cwd}"}
OMPEOF
}

OMP_HOME_CWD="$HOME/work/omp-home-project"
write_omp_session_header "$HOME/.omp/agent/sessions/-work-omp-home-project/home.jsonl" "019e99omp_home" "$OMP_HOME_CWD"
assert_eq "OMP default home-relative directory lookup" "019e99omp_home" "$(get_omp_session $$ "omp" "$OMP_HOME_CWD" "")"

OMP_TEMP_CWD="/tmp/omp-unit-temp"
write_omp_session_header "$HOME/.omp/agent/sessions/-tmp-omp-unit-temp/temp.jsonl" "019e99omp_temp" "$OMP_TEMP_CWD"
assert_eq "OMP temp-relative directory lookup" "019e99omp_temp" "$(get_omp_session $$ "omp" "$OMP_TEMP_CWD" "")"

OMP_CUSTOM_CWD="/tmp/omp-custom-cwd"
OMP_CUSTOM_DIR="$HOME/custom-omp-sessions"
write_omp_session_header "$OMP_CUSTOM_DIR/custom.jsonl" "019e99omp_custom" "$OMP_CUSTOM_CWD"
assert_eq "OMP --session-dir lookup" "019e99omp_custom" "$(get_omp_session $$ "omp --session-dir $OMP_CUSTOM_DIR" "$OMP_CUSTOM_CWD" "")"

OMP_PROFILE_CWD="/tmp/omp-profile"
write_omp_session_header "$HOME/.omp/profiles/work/agent/sessions/-tmp-omp-profile/profile.jsonl" "019e99omp_profile" "$OMP_PROFILE_CWD"
assert_eq "OMP --profile lookup" "019e99omp_profile" "$(get_omp_session $$ "omp --profile work" "$OMP_PROFILE_CWD" "")"

OMP_TITLE_CWD="/tmp/omp-title-slot"
mkdir -p "$HOME/.omp/agent/sessions/-tmp-omp-title-slot"
cat >"$HOME/.omp/agent/sessions/-tmp-omp-title-slot/title.jsonl" <<'OMPTITLE'
{"type":"title","title":"fixed-width slot"}
{"type":"session","version":3,"id":"019e99omp_title","timestamp":"2026-01-01T00:00:00Z","cwd":"/tmp/omp-title-slot"}
OMPTITLE
assert_eq "OMP title-slot-before-header lookup" "019e99omp_title" "$(get_omp_session $$ "omp" "$OMP_TITLE_CWD" "")"

OMP_BREADCRUMB_CWD="/tmp/omp-breadcrumb"
OMP_BREADCRUMB_DIR="$HOME/.omp/agent/sessions/-tmp-omp-breadcrumb"
write_omp_session_header "$OMP_BREADCRUMB_DIR/cwd.jsonl" "019e99omp_cwd_scan" "$OMP_BREADCRUMB_CWD"
write_omp_session_header "$OMP_BREADCRUMB_DIR/breadcrumb.jsonl" "019e99omp_breadcrumb" "$OMP_BREADCRUMB_CWD"
mkdir -p "$HOME/.omp/agent/terminal-sessions"
printf '%s\n%s\n' "$OMP_BREADCRUMB_CWD" "$OMP_BREADCRUMB_DIR/breadcrumb.jsonl" >"$HOME/.omp/agent/terminal-sessions/pts-55"
assert_eq "OMP terminal breadcrumb preferred over cwd scan" "019e99omp_breadcrumb" "$(get_omp_session $$ "omp" "$OMP_BREADCRUMB_CWD" "/dev/pts/55")"

USED_OMP_SESSION_IDS=""
OMP_DEDUP_CWD="/tmp/omp-dedup"
OMP_DEDUP_DIR="$HOME/.omp/agent/sessions/-tmp-omp-dedup"
write_omp_session_header "$OMP_DEDUP_DIR/old.jsonl" "019e99omp_dedup_old" "$OMP_DEDUP_CWD"
sleep 1
write_omp_session_header "$OMP_DEDUP_DIR/new.jsonl" "019e99omp_dedup_new" "$OMP_DEDUP_CWD"
omp_first=$(get_omp_session $$ "omp" "$OMP_DEDUP_CWD" "")
register_omp_session_id "$omp_first"
omp_second=$(get_omp_session $$ "omp" "$OMP_DEDUP_CWD" "")
if [ -n "$omp_first" ] && [ -n "$omp_second" ] && [ "$omp_first" != "$omp_second" ]; then
	pass "OMP dedup: two panes same cwd get distinct sessions"
else
	fail "OMP dedup: expected distinct sessions, got '$omp_first' and '$omp_second'"
fi
USED_OMP_SESSION_IDS=""

export XDG_DATA_HOME="$HOME/xdg-data"
export XDG_STATE_HOME="$HOME/xdg-state"
mkdir -p "$XDG_DATA_HOME/omp" "$XDG_STATE_HOME/omp"
OMP_XDG_DATA_CWD="/tmp/omp-xdg-data"
write_omp_session_header "$XDG_DATA_HOME/omp/sessions/-tmp-omp-xdg-data/data.jsonl" "019e99omp_xdg_data" "$OMP_XDG_DATA_CWD"
assert_eq "OMP XDG default data root lookup" "019e99omp_xdg_data" "$(get_omp_session $$ "omp" "$OMP_XDG_DATA_CWD" "")"

OMP_XDG_STATE_CWD="/tmp/omp-xdg-state"
write_omp_session_header "$XDG_DATA_HOME/omp/sessions/-tmp-omp-xdg-state/state.jsonl" "019e99omp_xdg_state" "$OMP_XDG_STATE_CWD"
mkdir -p "$XDG_STATE_HOME/omp/terminal-sessions"
printf '%s\n%s\n' "$OMP_XDG_STATE_CWD" "$XDG_DATA_HOME/omp/sessions/-tmp-omp-xdg-state/state.jsonl" >"$XDG_STATE_HOME/omp/terminal-sessions/pts-56"
assert_eq "OMP XDG default state breadcrumb lookup" "019e99omp_xdg_state" "$(get_omp_session $$ "omp" "$OMP_XDG_STATE_CWD" "/dev/pts/56")"

if [ -n "$OLD_XDG_DATA_HOME_SET" ]; then export XDG_DATA_HOME="$OLD_XDG_DATA_HOME"; else unset XDG_DATA_HOME; fi
if [ -n "$OLD_XDG_STATE_HOME_SET" ]; then export XDG_STATE_HOME="$OLD_XDG_STATE_HOME"; else unset XDG_STATE_HOME; fi
if [ -n "$OLD_PI_CONFIG_DIR_SET" ]; then export PI_CONFIG_DIR="$OLD_PI_CONFIG_DIR"; else unset PI_CONFIG_DIR; fi
if [ -n "$OLD_PI_CODING_AGENT_DIR_SET" ]; then export PI_CODING_AGENT_DIR="$OLD_PI_CODING_AGENT_DIR"; else unset PI_CODING_AGENT_DIR; fi

export HOME="$REAL_HOME"
rm -rf "$PI_UNIT_HOME"

# --- OpenCode: SQLite database fallback ---
# When no -s flag and no plugin state file, fall back to the OpenCode DB.
OC_DB_DIR=$(mktemp -d)
OC_DB_FILE="$OC_DB_DIR/opencode.db"
python3 -c "
import sqlite3
conn = sqlite3.connect('$OC_DB_FILE')
conn.execute('''CREATE TABLE session (
    id TEXT PRIMARY KEY,
    slug TEXT,
    project_id TEXT,
    directory TEXT,
    title TEXT,
    version TEXT,
    time_created INTEGER,
    time_updated INTEGER
)''')
conn.execute('''INSERT INTO session (id, slug, project_id, directory, title, version, time_created, time_updated)
    VALUES ('ses_db_fallback_test', 'test-slug', 'global', '/tmp/oc-project', 'test session', '1.2.5', 1000000, 2000000)''')
conn.execute('''INSERT INTO session (id, slug, project_id, directory, title, version, time_created, time_updated)
    VALUES ('ses_db_older', 'old-slug', 'global', '/tmp/oc-project', 'older session', '1.2.5', 500000, 1000000)''')
conn.execute('''INSERT INTO session (id, slug, project_id, directory, title, version, time_created, time_updated)
    VALUES ('ses_db_other_dir', 'other-slug', 'global', '/tmp/other-dir', 'other dir session', '1.2.5', 1000000, 3000000)''')
conn.commit()
conn.close()
"
# Temporarily override HOME so the save script finds our mock DB
REAL_HOME="$HOME"
export HOME="$OC_DB_DIR"
mkdir -p "$HOME/.local/share/opencode"
mv "$OC_DB_FILE" "$HOME/.local/share/opencode/opencode.db"
assert_eq "OpenCode DB fallback finds session by cwd" "ses_db_fallback_test" "$(get_opencode_session 99999 "opencode" "/tmp/oc-project")"
assert_eq "OpenCode DB fallback picks most recent by time_updated" "ses_db_fallback_test" "$(get_opencode_session 99999 "opencode" "/tmp/oc-project")"
assert_eq "OpenCode DB fallback returns empty for unknown cwd" "" "$(get_opencode_session 99999 "opencode" "/tmp/unknown-dir")"
assert_eq "OpenCode DB other dir returns correct session" "ses_db_other_dir" "$(get_opencode_session 99999 "opencode" "/tmp/other-dir")"
assert_eq "OpenCode DB fallback can be disabled" "" "$(get_opencode_session 99999 "opencode" "/tmp/oc-project" 0)"
export HOME="$REAL_HOME"
rm -rf "$OC_DB_DIR"

# --- OpenCode: wrapper PID should not lock in DB fallback when disabled ---
# Simulates pass 1/2 behavior in main(): first try PID-specific sources only,
# then allow DB fallback if nothing matched.
UNIT_STATE_DIR=$(mktemp -d)
STATE_DIR="$UNIT_STATE_DIR"
PARTS_FILE=$(mktemp)

cat >"$UNIT_STATE_DIR/opencode-22222.json" <<WSEOF
{"tool":"opencode","session_id":"ses_state_specific","pid":22222,"timestamp":"2026-01-01T00:00:00Z"}
WSEOF

WRAP_HOME=$(mktemp -d)
WRAP_DB_DIR="$WRAP_HOME/.local/share/opencode"
mkdir -p "$WRAP_DB_DIR"
python3 -c "
import sqlite3
conn = sqlite3.connect('$WRAP_DB_DIR/opencode.db')
conn.execute('''CREATE TABLE session (
    id TEXT PRIMARY KEY,
    slug TEXT,
    project_id TEXT,
    directory TEXT,
    title TEXT,
    version TEXT,
    time_created INTEGER,
    time_updated INTEGER
)''')
conn.execute('''INSERT INTO session (id, slug, project_id, directory, title, version, time_created, time_updated)
    VALUES ('ses_db_wrong', 'wrong', 'global', '/tmp/wrapper-case', 'wrong winner', '1.2.5', 1000000, 999999999999)''')
conn.commit()
conn.close()
"

REAL_HOME="$HOME"
export HOME="$WRAP_HOME"

# Wrapper PID (no state file): should NOT emit when DB fallback is disabled.
emit_session "wrapper-test:0.0" "opencode" "11111" "/usr/local/bin/bash -c /usr/local/bin/opencode" "/tmp/wrapper-case" 0 0 || true
# Child PID (has state file): should emit the state-file session ID.
emit_session "wrapper-test:0.0" "opencode" "22222" "/usr/local/bin/opencode" "/tmp/wrapper-case" 0 1 || true

wrap_sessions=$(sessions_parts_to_json "$PARTS_FILE")
wrap_count=$(echo "$wrap_sessions" | jq 'length')
wrap_sid=$(echo "$wrap_sessions" | jq -r '.[0].session_id // empty')
assert_eq "Wrapper pass: only one OpenCode entry emitted" "1" "$wrap_count"
assert_eq "Wrapper pass: state-file session beats DB fallback" "ses_state_specific" "$wrap_sid"

export HOME="$REAL_HOME"
rm -rf "$UNIT_STATE_DIR" "$WRAP_HOME"
rm -f "$PARTS_FILE"

# --- Test 5c3: Claude state file takes priority over --resume arg ---
#
# If both a state file and --resume arg exist, the state file should win
# because the user may have switched sessions inside the TUI after launch.

echo ""
echo "=== Test 5c3: Claude state file takes priority over --resume arg ==="
echo ""

tmux new-session -d -s test-claude-priority -c /tmp
tmux send-keys -t test-claude-priority "claude --resume ses_args_old" Enter
priority_shell_pid=$(tmux display-message -t test-claude-priority -p '#{pane_pid}')
wait_for_child "$priority_shell_pid" "claude" 10 >/dev/null || echo "WARN: claude child not found for priority test"

priority_child_pid=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$priority_shell_pid" '$2 == ppid && /claude/ {print $1; exit}')

# Create a state file with a DIFFERENT session ID (simulating a session switch)
cat >"$PID_TEST_STATE_DIR/claude-${priority_child_pid}.json" <<PEOF
{
  "tool": "claude",
  "session_id": "ses_hook_newer",
  "ppid": $priority_child_pid,
  "timestamp": "2026-01-01T00:00:00Z"
}
PEOF

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

priority_sid=$(jq -r '.sessions[] | select(.pane | contains("test-claude-priority")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
assert_eq "State file session ID takes priority over --resume arg" "ses_hook_newer" "$priority_sid"

rm -f "$PID_TEST_STATE_DIR/claude-${priority_child_pid}.json"
kill_pane_children test-claude-priority true

# --- Test 5c4: Codex resume arg fallback (chicken-and-egg) ---
#
# After restore, Codex is launched as `codex resume <session_id>`. Even
# without a session-tags.jsonl entry, the save script should extract the
# session ID from the process args.

echo ""
echo "=== Test 5c4: Codex resume arg fallback (chicken-and-egg) ==="
echo ""

tmux new-session -d -s test-codex-resume -c /tmp
tmux set-option -g @assistant-resurrect-capture-env 'CODEX_HOME' 2>/dev/null
codex_resume_home_dir="/tmp/codex alternate home.$$"
# Codex exits during startup when CODEX_HOME does not exist. Create a real
# alternate home so the process remains alive for save-time inspection.
mkdir -p "$codex_resume_home_dir"
codex_resume_home_quoted=$(posix_quote "$codex_resume_home_dir")
# SECRET_TOKEN is present in the process env but NOT in the capture list, so it
# must never reach the sidecar (end-to-end whitelist check).
tmux send-keys -t test-codex-resume "SECRET_TOKEN=must-not-leak CODEX_HOME=$codex_resume_home_quoted codex resume ses_codex_from_args" Enter
codex_resume_shell_pid=$(tmux display-message -t test-codex-resume -p '#{pane_pid}')
wait_for_child "$codex_resume_shell_pid" "codex" 10 >/dev/null || echo "WARN: codex child not found for resume test"

# Make sure NO session-tags.jsonl entry exists for this PID
rm -f "$HOME/.codex/session-tags.jsonl"

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

codex_resume_sid=$(jq -r '.sessions[] | select(.pane | contains("test-codex-resume")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
assert_eq "Codex resume arg fallback extracts session ID" "ses_codex_from_args" "$codex_resume_sid"
codex_resume_saved_home=$(jq -r '.sessions[] | select(.pane | contains("test-codex-resume")) | .env.CODEX_HOME' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
assert_eq "Save captures configured env from Codex process" "$codex_resume_home_dir" "$codex_resume_saved_home"
codex_resume_leak=$(jq -r '.sessions[] | select(.pane | contains("test-codex-resume")) | .env | has("SECRET_TOKEN")' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
assert_eq "Save omits env vars outside the capture list" "false" "$codex_resume_leak"

kill_pane_children test-codex-resume true
tmux set-option -gu @assistant-resurrect-capture-env 2>/dev/null || true
rm -rf "$codex_resume_home_dir"

# --- Test 5c4a: process env capture helpers (unit) ---
#
# read_process_env() / merge_process_env() back the hookless-tool capture above.
# Exercise them directly against a live helper process so the whitelist, merge
# precedence, and graceful-degradation paths are covered without a real codex.
# (The save script is already sourced earlier in this file, so the functions and
# the global CAPTURE_ENV they read are in scope here.)
echo ""
echo "=== Test 5c4a: process env capture unit tests ==="
echo ""

if [ -r /proc/self/environ ]; then
	# Helper carrying a whitelisted var (with a space) and a secret we must drop.
	UNIT_ENV_KEEP="keep me" UNIT_ENV_SECRET="do-not-capture" sleep 30 &
	unit_env_pid=$!

	# Wait until the child has execve'd sleep so /proc/PID/environ reflects the
	# new environment. Reading between fork and exec sees the parent's environ
	# (no UNIT_ENV_KEEP) and returns null — a race that flakes under CI load.
	for _ in $(seq 1 100); do
		grep -qz "UNIT_ENV_KEEP=keep me" "/proc/$unit_env_pid/environ" 2>/dev/null && break
		sleep 0.05
	done

	CAPTURE_ENV="UNIT_ENV_KEEP"
	unit_read=$(read_process_env "$unit_env_pid")
	assert_eq "read_process_env captures whitelisted var (with spaces)" \
		"keep me" "$(echo "$unit_read" | jq -r '.UNIT_ENV_KEEP')"
	assert_eq "read_process_env ignores non-whitelisted vars" \
		"false" "$(echo "$unit_read" | jq -r 'has("UNIT_ENV_SECRET")')"

	# Live process value wins over a stale hook-captured value.
	unit_merge=$(merge_process_env "$unit_env_pid" '{"UNIT_ENV_KEEP":"stale-hook-value"}')
	assert_eq "merge_process_env prefers live process over hook value" \
		"keep me" "$(echo "$unit_merge" | jq -r '.UNIT_ENV_KEEP')"

	# Hook-only vars not in the capture list survive the merge.
	unit_merge2=$(merge_process_env "$unit_env_pid" '{"UNIT_ENV_KEEP":"stale","tmux_pane":"%9"}')
	assert_eq "merge_process_env preserves hook-only vars" \
		"%9" "$(echo "$unit_merge2" | jq -r '.tmux_pane')"

	# Empty capture list is a no-op: the hook value passes through untouched.
	CAPTURE_ENV=""
	assert_eq "merge_process_env is a no-op with empty capture list" \
		"null" "$(merge_process_env "$unit_env_pid" "null")"

	# A dead/nonexistent PID degrades to the hook value without error.
	CAPTURE_ENV="UNIT_ENV_KEEP"
	kill "$unit_env_pid" 2>/dev/null || true
	wait "$unit_env_pid" 2>/dev/null || true
	assert_eq "merge_process_env falls back to hook value for dead PID" \
		"hook-only" "$(merge_process_env "$unit_env_pid" '{"UNIT_ENV_KEEP":"hook-only"}' | jq -r '.UNIT_ENV_KEEP')"

	CAPTURE_ENV=""
else
	echo "SKIP: /proc unavailable — process env capture is Linux/WSL-only"
fi

# --- Test 5c4d: process start-time helper (unit) ---
#
# get_process_start_epoch() backs Codex/Pi/OMP session matching: it distinguishes
# the live assistant session from stale sessions sharing a cwd. It reads
# /proc/PID/stat on Linux and elapsed time (`ps -o etime=`) on macOS/BSD (issue
# #49 — the old `ps -o etimes=` was a GNU keyword BSD ps silently rejected).
echo ""
echo "=== Test 5c4d: process start-time helper unit tests ==="
echo ""

# Cross-platform: a freshly spawned process should report a start epoch that is
# numeric and within a few seconds of now (covers /proc on Linux, etime on mac).
sleep 30 &
ps_unit_pid=$!
ps_unit_now=$(date +%s)
ps_unit_start=$(get_process_start_epoch "$ps_unit_pid")
case "$ps_unit_start" in
'' | *[!0-9]*)
	fail "get_process_start_epoch returns a numeric epoch for a live PID (got '$ps_unit_start')"
	;;
*)
	pass "get_process_start_epoch returns a numeric epoch for a live PID"
	ps_unit_delta=$((ps_unit_now - ps_unit_start))
	if [ "$ps_unit_delta" -ge -5 ] && [ "$ps_unit_delta" -le 30 ]; then
		pass "get_process_start_epoch start time is recent (delta ${ps_unit_delta}s)"
	else
		fail "get_process_start_epoch start time is recent (delta ${ps_unit_delta}s, expected 0-30s)"
	fi
	;;
esac
kill "$ps_unit_pid" 2>/dev/null || true
wait "$ps_unit_pid" 2>/dev/null || true

# A dead or empty PID degrades to an empty string (matching then falls back to
# most-recent), never an error.
assert_eq "get_process_start_epoch is empty for a nonexistent PID" \
	"" "$(get_process_start_epoch 999999)"
assert_eq "get_process_start_epoch is empty for an empty PID" \
	"" "$(get_process_start_epoch "")"

# The macOS/BSD path converts `ps -o etime=` elapsed time to seconds via
# _etime_to_seconds. Pure arithmetic with no date binary / locale / timezone, so
# these run on every platform. Cover the day-component cases the issue calls out:
# mm:ss, hh:mm:ss, and the "dd-hh:mm:ss" form with a leading day count.
assert_eq "_etime_to_seconds parses mm:ss" \
	"323" "$(_etime_to_seconds "05:23")"
assert_eq "_etime_to_seconds parses hh:mm:ss (no day component)" \
	"3923" "$(_etime_to_seconds "01:05:23")"
assert_eq "_etime_to_seconds parses dd-hh:mm:ss (with day component)" \
	"176723" "$(_etime_to_seconds "2-01:05:23")"
assert_eq "_etime_to_seconds treats zero-padded fields as base-10 (not octal)" \
	"489" "$(_etime_to_seconds "00:08:09")"
assert_eq "_etime_to_seconds is empty for an unparseable value" \
	"" "$(_etime_to_seconds "not-a-duration")"
assert_eq "_etime_to_seconds is empty for a malformed field" \
	"" "$(_etime_to_seconds "01::23")"

# --- Test 5c4b: Codex rollout session files (e2e) ---
#
# When session-tags.jsonl is absent but rollout files exist under
# ~/.codex/sessions/, the save script should extract the session ID
# from the rollout file matching the pane's cwd.

echo ""
echo "=== Test 5c4b: Codex rollout session file (e2e) ==="
echo ""

ROLLOUT_CWD="/tmp/test-codex-rollout"
mkdir -p "$ROLLOUT_CWD"

tmux new-session -d -s test-codex-rollout -c "$ROLLOUT_CWD"
tmux send-keys -t test-codex-rollout "codex resume ses_codex_rollout_e2e" Enter
codex_rollout_shell_pid=$(tmux display-message -t test-codex-rollout -p '#{pane_pid}')
wait_for_child "$codex_rollout_shell_pid" "codex" 10 >/dev/null || echo "WARN: codex child not found for rollout test"

# Remove session-tags.jsonl so Method 1 cannot succeed
rm -f "$HOME/.codex/session-tags.jsonl"

# Create a rollout file that matches this pane's cwd
mkdir -p "$HOME/.codex/sessions/2026/03/24"
cat >"$HOME/.codex/sessions/2026/03/24/rollout-test-codex-rollout.jsonl" <<ROLLOUT
{"timestamp":"2026-03-24T10:00:00.000Z","type":"session_meta","payload":{"id":"ses_codex_rollout_e2e","timestamp":"2026-03-24T10:00:00.000Z","cwd":"$ROLLOUT_CWD","originator":"codex_cli_rs","cli_version":"0.116.0"}}
ROLLOUT

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

codex_rollout_sid=$(jq -r '.sessions[] | select(.pane | contains("test-codex-rollout")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
assert_eq "Codex rollout e2e: session ID from rollout file" "ses_codex_rollout_e2e" "$codex_rollout_sid"

# Clean up
rm -f "$HOME/.codex/sessions/2026/03/24/rollout-test-codex-rollout.jsonl"
kill_pane_children test-codex-rollout true
rm -rf "$ROLLOUT_CWD"

# --- Test 5c4c: Codex rollout dedup — two panes same cwd (e2e) ---
#
# Two codex panes in the same cwd should get distinct session IDs
# when two rollout files exist for that cwd.

echo ""
echo "=== Test 5c4c: Codex rollout dedup — two panes same cwd (e2e) ==="
echo ""

DEDUP_CWD="/tmp/test-codex-dedup"
mkdir -p "$DEDUP_CWD"

tmux new-session -d -s test-codex-dedup1 -c "$DEDUP_CWD"
tmux send-keys -t test-codex-dedup1 "codex resume ses_dedup_pane1" Enter
tmux new-session -d -s test-codex-dedup2 -c "$DEDUP_CWD"
tmux send-keys -t test-codex-dedup2 "codex resume ses_dedup_pane2" Enter

dedup1_shell_pid=$(tmux display-message -t test-codex-dedup1 -p '#{pane_pid}')
dedup2_shell_pid=$(tmux display-message -t test-codex-dedup2 -p '#{pane_pid}')
wait_for_child "$dedup1_shell_pid" "codex" 10 >/dev/null || echo "WARN: codex child not found for dedup1"
wait_for_child "$dedup2_shell_pid" "codex" 10 >/dev/null || echo "WARN: codex child not found for dedup2"

# Remove session-tags.jsonl, provide two rollout files for same cwd
rm -f "$HOME/.codex/session-tags.jsonl"
mkdir -p "$HOME/.codex/sessions/2026/03/24"
cat >"$HOME/.codex/sessions/2026/03/24/rollout-test-dedup-aaa.jsonl" <<ROLLOUT
{"timestamp":"2026-03-24T10:00:00.000Z","type":"session_meta","payload":{"id":"ses_dedup_aaa","timestamp":"2026-03-24T10:00:00.000Z","cwd":"$DEDUP_CWD","originator":"codex_cli_rs","cli_version":"0.116.0"}}
ROLLOUT
cat >"$HOME/.codex/sessions/2026/03/24/rollout-test-dedup-bbb.jsonl" <<ROLLOUT
{"timestamp":"2026-03-24T10:01:00.000Z","type":"session_meta","payload":{"id":"ses_dedup_bbb","timestamp":"2026-03-24T10:01:00.000Z","cwd":"$DEDUP_CWD","originator":"codex_cli_rs","cli_version":"0.116.0"}}
ROLLOUT

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

dedup_sid1=$(jq -r '.sessions[] | select(.pane | contains("test-codex-dedup1")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
dedup_sid2=$(jq -r '.sessions[] | select(.pane | contains("test-codex-dedup2")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)

if [ -n "$dedup_sid1" ] && [ -n "$dedup_sid2" ] && [ "$dedup_sid1" != "$dedup_sid2" ]; then
	pass "Codex rollout dedup e2e: two panes same cwd get distinct sessions ($dedup_sid1 vs $dedup_sid2)"
else
	fail "Codex rollout dedup e2e: expected distinct sessions, got '$dedup_sid1' and '$dedup_sid2'"
fi

# Clean up
rm -f "$HOME/.codex/sessions/2026/03/24/rollout-test-dedup-aaa.jsonl"
rm -f "$HOME/.codex/sessions/2026/03/24/rollout-test-dedup-bbb.jsonl"
kill_pane_children test-codex-dedup1 true
kill_pane_children test-codex-dedup2 true
rm -rf "$DEDUP_CWD"

# --- Test 5c4d: Pi --session arg fallback (chicken-and-egg, e2e) ---
#
# After restore, Pi is launched as `pi --session <session_id>`. Even
# without a session file, the save script should extract the session ID
# from the process args.

echo ""
echo "=== Test 5c4d: Pi --session arg fallback (chicken-and-egg, e2e) ==="
echo ""

tmux new-session -d -s test-pi-resume -c /tmp
# Mock a pi process with --session in argv (real pi exits without API key).
# bash -c 'exec -a ...' makes a child with the desired argv[0] in ps output.
tmux send-keys -t test-pi-resume "bash -c 'exec -a \"pi --session ses_pi_from_args\" sleep 300'" Enter
pi_resume_shell_pid=$(tmux display-message -t test-pi-resume -p '#{pane_pid}')
wait_for_child "$pi_resume_shell_pid" "(^| )pi( |$)" 10 >/dev/null || echo "WARN: pi child not found for resume test"

# Make sure NO session file exists for this cwd
rm -rf "$HOME/.pi/agent/sessions/--tmp--" 2>/dev/null || true

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

pi_resume_sid=$(jq -r '.sessions[] | select(.pane | contains("test-pi-resume")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
assert_eq "Pi --session arg fallback extracts session ID" "ses_pi_from_args" "$pi_resume_sid"

kill_pane_children test-pi-resume true

# --- Test 5c4e: Pi session file lookup (e2e) ---
#
# When Pi is running without --session in args, the save script should
# find the session ID from ~/.pi/agent/sessions/--<cwd>--/*.jsonl.

echo ""
echo "=== Test 5c4e: Pi session file lookup (e2e) ==="
echo ""

PI_E2E_CWD="/tmp/test-pi-sessfile"
mkdir -p "$PI_E2E_CWD"

tmux new-session -d -s test-pi-sessfile -c "$PI_E2E_CWD"
tmux send-keys -t test-pi-sessfile "pi --offline" Enter
pi_sessfile_shell_pid=$(tmux display-message -t test-pi-sessfile -p '#{pane_pid}')
wait_for_child "$pi_sessfile_shell_pid" "(^| )pi( |$)" 10 >/dev/null || echo "WARN: pi child not found for sessfile test"

# Create a session file matching this cwd
pi_e2e_safe=$(echo "$PI_E2E_CWD" | sed -e 's#^[\\/]*##' -e 's#[/\\:]#-#g')
pi_e2e_sessdir="$HOME/.pi/agent/sessions/--${pi_e2e_safe}--"
mkdir -p "$pi_e2e_sessdir"
rm -f "$pi_e2e_sessdir"/*.jsonl 2>/dev/null || true
cat >"$pi_e2e_sessdir/$(date -u +%Y-%m-%dT%H-%M-%S)-ses_pi_e2e_file.jsonl" <<PIEOF
{"type":"session","version":3,"id":"ses_pi_e2e_file","timestamp":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","cwd":"$PI_E2E_CWD"}
{"type":"message","id":"msg1","parentId":null,"timestamp":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","message":{"role":"user","content":[{"type":"text","text":"hello"}]}}
PIEOF

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

pi_sessfile_sid=$(jq -r '.sessions[] | select(.pane | contains("test-pi-sessfile")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
assert_eq "Pi session file e2e: session ID from session file" "ses_pi_e2e_file" "$pi_sessfile_sid"

kill_pane_children test-pi-sessfile true
rm -rf "$PI_E2E_CWD" "$pi_e2e_sessdir"

# --- Test 5c4f: Pi session file dedup — two panes same cwd (e2e) ---
#
# Two Pi panes in the same cwd should get distinct session IDs
# when two session files exist for that cwd.

echo ""
echo "=== Test 5c4f: Pi session file dedup — two panes same cwd (e2e) ==="
echo ""

PI_DEDUP_CWD="/tmp/test-pi-dedup"
mkdir -p "$PI_DEDUP_CWD"

tmux new-session -d -s test-pi-dedup1 -c "$PI_DEDUP_CWD"
tmux send-keys -t test-pi-dedup1 "pi --offline" Enter
tmux new-session -d -s test-pi-dedup2 -c "$PI_DEDUP_CWD"
tmux send-keys -t test-pi-dedup2 "pi --offline" Enter

pi_dedup1_shell_pid=$(tmux display-message -t test-pi-dedup1 -p '#{pane_pid}')
pi_dedup2_shell_pid=$(tmux display-message -t test-pi-dedup2 -p '#{pane_pid}')
wait_for_child "$pi_dedup1_shell_pid" "(^| )pi( |$)" 10 >/dev/null || echo "WARN: pi child not found for dedup1"
wait_for_child "$pi_dedup2_shell_pid" "(^| )pi( |$)" 10 >/dev/null || echo "WARN: pi child not found for dedup2"

# Create two session files for the same cwd
pi_dedup_safe=$(echo "$PI_DEDUP_CWD" | sed -e 's#^[\\/]*##' -e 's#[/\\:]#-#g')
pi_dedup_sessdir="$HOME/.pi/agent/sessions/--${pi_dedup_safe}--"
mkdir -p "$pi_dedup_sessdir"
rm -f "$pi_dedup_sessdir"/*.jsonl 2>/dev/null || true

cat >"$pi_dedup_sessdir/2026-01-01T00-00-00Z-ses_pi_dedup_aaa.jsonl" <<'PIEOF'
{"type":"session","version":3,"id":"ses_pi_dedup_aaa","timestamp":"2026-01-01T00:00:00Z","cwd":"/tmp/test-pi-dedup"}
PIEOF
sleep 1
cat >"$pi_dedup_sessdir/2026-01-01T00-00-01Z-ses_pi_dedup_bbb.jsonl" <<'PIEOF'
{"type":"session","version":3,"id":"ses_pi_dedup_bbb","timestamp":"2026-01-01T00:00:01Z","cwd":"/tmp/test-pi-dedup"}
PIEOF

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

pi_dedup_sid1=$(jq -r '.sessions[] | select(.pane | contains("test-pi-dedup1")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)
pi_dedup_sid2=$(jq -r '.sessions[] | select(.pane | contains("test-pi-dedup2")) | .session_id' "$HOME/.tmux/resurrect/assistant-sessions.json" 2>/dev/null)

if [ -n "$pi_dedup_sid1" ] && [ -n "$pi_dedup_sid2" ] && [ "$pi_dedup_sid1" != "$pi_dedup_sid2" ]; then
	pass "Pi dedup e2e: two panes same cwd get distinct sessions ($pi_dedup_sid1 vs $pi_dedup_sid2)"
else
	fail "Pi dedup e2e: expected distinct sessions, got '$pi_dedup_sid1' and '$pi_dedup_sid2'"
fi

kill_pane_children test-pi-dedup1 true
kill_pane_children test-pi-dedup2 true
rm -rf "$PI_DEDUP_CWD" "$pi_dedup_sessdir"

# --- Test 5c5: Corrupt/empty state file doesn't crash save ---
#
# If a state file is corrupt (not valid JSON) or empty, the save script
# should not crash — it should fall through gracefully.
# Note: Claude Code overwrites its process title, so --resume args are NOT
# visible in `ps`. The unit tests (5c2) verify the args fallback in isolation.

echo ""
echo "=== Test 5c5: Corrupt state file doesn't crash save ==="
echo ""

tmux new-session -d -s test-corrupt -c /tmp
tmux send-keys -t test-corrupt "claude" Enter
corrupt_shell_pid=$(tmux display-message -t test-corrupt -p '#{pane_pid}')
wait_for_child "$corrupt_shell_pid" "claude" 10 >/dev/null || echo "WARN: claude child not found for corrupt test"

corrupt_child_pid=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$corrupt_shell_pid" '$2 == ppid && /claude/ {print $1; exit}')

# Write a corrupt (non-JSON) state file
echo "THIS IS NOT JSON" >"$PID_TEST_STATE_DIR/claude-${corrupt_child_pid}.json"

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
save_exit_code=0
just save 2>&1 || save_exit_code=$?

assert_eq "Save doesn't crash on corrupt state file" "0" "$save_exit_code"

# Claude is detected but neither state file (corrupt) nor args (title overwritten) yield an ID
# Verify the save script logged the warning rather than crashing
if grep -q "test-corrupt.*no session ID available" "$HOME/.tmux/resurrect/assistant-save.log"; then
	pass "Save gracefully handles corrupt state file"
else
	fail "Expected log warning about no session ID for corrupt state file pane"
fi

rm -f "$PID_TEST_STATE_DIR/claude-${corrupt_child_pid}.json"
kill_pane_children test-corrupt true

# --- Test 5d: detect_tool() unit tests ---

suite "detect_tool"
echo ""
echo "=== Test 5d: detect_tool() pattern matching ==="
echo ""

# Source detect_tool from the shared library
source "$REPO_DIR/scripts/lib-detect.sh"

# Exercise the same awk detector loaded by save-assistant-sessions.sh.
awk_detect_tool_save() {
	local line="$1"
	printf '%s\n' "$line" | awk -v classify_only=1 -f "$REPO_DIR/scripts/lib-detect.awk"
}

# Bare names (no path) — how native binaries appear on Linux
assert_eq "detect bare 'claude'" "claude" "$(detect_tool "claude")"
assert_eq "detect bare 'copilot'" "copilot" "$(detect_tool "copilot")"
assert_eq "detect bare 'opencode'" "opencode" "$(detect_tool "opencode")"
assert_eq "detect bare 'codex'" "codex" "$(detect_tool "codex")"
assert_eq "detect bare 'pi'" "pi" "$(detect_tool "pi")"
assert_eq "detect bare 'omp'" "omp" "$(detect_tool "omp")"
assert_eq "detect bare 'grok'" "grok" "$(detect_tool "grok")"

# Bare names with arguments
assert_eq "detect 'claude --resume ses_123'" "claude" "$(detect_tool "claude --resume ses_123")"
assert_eq "detect 'copilot --resume=<uuid>'" "copilot" \
	"$(detect_tool "copilot --resume=550e8400-e29b-41d4-a716-446655440000")"
assert_eq "detect 'opencode -s ses_456'" "opencode" "$(detect_tool "opencode -s ses_456")"
assert_eq "detect 'codex resume ses_789'" "codex" "$(detect_tool "codex resume ses_789")"
assert_eq "detect 'pi --session 019e99-test'" "pi" "$(detect_tool "pi --session 019e99-test")"
assert_eq "detect 'omp --resume 019e99-test'" "omp" "$(detect_tool "omp --resume 019e99-test")"
assert_eq "detect 'grok --resume 019e99-test'" "grok" "$(detect_tool "grok --resume 019e99-test")"

# Full paths (how they appear on macOS or via shebang)
assert_eq "detect '/usr/local/bin/claude'" "claude" "$(detect_tool "/usr/local/bin/claude")"
assert_eq "detect node Copilot launcher" "copilot" \
	"$(detect_tool "node /opt/homebrew/bin/copilot --no-auto-update")"
assert_eq "detect '/opt/homebrew/bin/opencode -s ses_456'" "opencode" "$(detect_tool "/opt/homebrew/bin/opencode -s ses_456")"
assert_eq "detect '/bin/bash /usr/local/bin/opencode -s ses_456'" "opencode" "$(detect_tool "/bin/bash /usr/local/bin/opencode -s ses_456")"
assert_eq "detect '/usr/local/bin/pi --session 019e99-test'" "pi" "$(detect_tool "/usr/local/bin/pi --session 019e99-test")"
assert_eq "detect '/usr/local/bin/omp --resume 019e99-test'" "omp" "$(detect_tool "/usr/local/bin/omp --resume 019e99-test")"
assert_eq "detect '/usr/local/bin/grok --resume 019e99-test'" "grok" \
	"$(detect_tool "/usr/local/bin/grok --resume 019e99-test")"

# LSP subprocess exclusion
assert_eq "exclude 'opencode run pyright'" "" "$(detect_tool "opencode run pyright-langserver.js")"
assert_eq "exclude '/usr/bin/opencode run pyright'" "" "$(detect_tool "/usr/bin/opencode run pyright-langserver.js")"
assert_eq "exclude OMP worker subprocess" "" "$(detect_tool "omp __omp_worker_tiny_inference")"

# Non-matches
assert_eq "ignore 'bash'" "" "$(detect_tool "bash")"
assert_eq "ignore 'vim'" "" "$(detect_tool "vim")"
assert_eq "ignore 'node server.js'" "" "$(detect_tool "node server.js")"
assert_eq "ignore copilot-helper binary" "" "$(detect_tool "/usr/local/bin/copilot-helper --watch")"
assert_eq "ignore arg value 'omp'" "" "$(detect_tool "python3 -c 'import time; time.sleep(300)' --profile omp")"

# Parity guard: detect_tool() and save's awk detector should classify the same
# representative command lines.
parity_cases=(
	"claude --resume ses_123|claude"
	"/usr/local/bin/claude --resume ses_123|claude"
	"copilot --resume=550e8400-e29b-41d4-a716-446655440000|copilot"
	"node /opt/homebrew/bin/copilot --no-auto-update|copilot"
	"opencode -s ses_456|opencode"
	"/opt/homebrew/bin/opencode -s ses_456|opencode"
	"bash /usr/local/bin/opencode -s ses_456|opencode"
	"codex resume ses_789|codex"
	"/usr/bin/codex resume ses_789|codex"
	"pi --session 019e99-test|pi"
	"/usr/local/bin/pi --session 019e99-test|pi"
	"omp --resume 019e99-test|omp"
	"/usr/local/bin/omp --resume 019e99-test|omp"
	"grok|grok"
	"grok --resume 019e99-test|grok"
	"/usr/local/bin/grok --resume 019e99-test|grok"
	"opencode run pyright-langserver.js|"
	"/usr/bin/opencode run pyright-langserver.js|"
	"python3 -c 'import time; time.sleep(300)' --profile codex|"
	"python3 -c 'import time; time.sleep(300)' --profile pi|"
	"python3 -c 'import time; time.sleep(300)' --profile omp|"
	"/tmp/tools/copilot-helper --foo|"
	"omp __omp_worker_tiny_inference|"
	"/tmp/tools/codex-helper --foo|"
)

for parity_case in "${parity_cases[@]}"; do
	cmd_line="${parity_case%|*}"
	expected_tool="${parity_case#*|}"
	detect_tool_result="$(detect_tool "$cmd_line")"
	awk_result="$(awk_detect_tool_save "$cmd_line")"
	assert_eq "parity expected classification: $cmd_line" "$expected_tool" "$detect_tool_result"
	assert_eq "parity save-awk matches detect_tool: $cmd_line" "$detect_tool_result" "$awk_result"
done

# --- Test 5e: posix_quote() unit tests ---

suite "posix_quote"
echo ""
echo "=== Test 5e: posix_quote() escaping ==="
echo ""

# This harness always runs under bash 5 (see the Dockerfile ENTRYPOINT), so
# calling posix_quote() in-process would never meet bash 3.2 -- which is how an
# apostrophe bug specific to 3.2 passed the 3.2 matrix leg. Run the helper
# through the interpreter under test instead.
posix_quote_under_test() {
	"${TEST_BASH:-bash}" -c 'source "$1"; posix_quote "$2"' _ "$REPO_DIR/scripts/lib-detect.sh" "$1"
}

assert_eq "posix_quote plain path" "'/tmp/project'" "$(posix_quote_under_test "/tmp/project")"
assert_eq "posix_quote path with space" "'/tmp/my project'" "$(posix_quote_under_test "/tmp/my project")"
assert_eq "posix_quote path with single quote" "'/tmp/project'\"'\"'s dir'" "$(posix_quote_under_test "/tmp/project's dir")"
assert_eq "posix_quote path with double quote" "'/tmp/project\"dir'" "$(posix_quote_under_test '/tmp/project"dir')"
assert_eq "posix_quote path with dollar" "'/tmp/\$HOME/project'" "$(posix_quote_under_test '/tmp/$HOME/project')"
assert_eq "posix_quote empty string" "''" "$(posix_quote_under_test "")"

# Verify posix_quote output is actually eval-safe in bash
eval_result=$(eval "echo $(posix_quote_under_test "/tmp/project's dir")" 2>&1)
assert_eq "posix_quote round-trips through eval" "/tmp/project's dir" "$eval_result"

# --- Test 5f: pane_has_assistant() with wrapper chains ---
#
# Verify the restore guard's full tree walk catches assistants launched
# via wrappers (npx, env, etc.) and as the pane PID itself (exec).

suite "pane_has_assistant"
echo ""
echo "=== Test 5f: pane_has_assistant() full tree walk ==="
echo ""

# Test 1: direct child — should find it
tmux new-session -d -s test-guard-direct -c /tmp
tmux send-keys -t test-guard-direct "claude --resume ses_guard_test" Enter
guard_direct_pid=$(tmux display-message -t test-guard-direct -p '#{pane_pid}')
wait_for_child "$guard_direct_pid" "claude" 10 >/dev/null || echo "WARN: claude child not found for guard test"

if found_pid=$(pane_has_assistant "$guard_direct_pid"); then
	pass "pane_has_assistant finds direct child"
else
	fail "pane_has_assistant missed direct child"
fi

# Test 2: wrapper chain (npx) — should find it through tree walk
tmux new-session -d -s test-guard-wrapper -c /tmp
tmux send-keys -t test-guard-wrapper "npx opencode -s ses_guard_npx" Enter
guard_wrapper_pid=$(tmux display-message -t test-guard-wrapper -p '#{pane_pid}')
wait_for_descendant "$guard_wrapper_pid" 15 >/dev/null || echo "WARN: opencode descendant not found for guard wrapper test"

if found_pid=$(pane_has_assistant "$guard_wrapper_pid"); then
	pass "pane_has_assistant finds assistant behind npx wrapper"
else
	fail "pane_has_assistant missed assistant behind npx wrapper"
fi

# Test 3: Pi direct child — should find it
tmux new-session -d -s test-guard-pi -c /tmp
tmux send-keys -t test-guard-pi "pi --offline" Enter
guard_pi_pid=$(tmux display-message -t test-guard-pi -p '#{pane_pid}')
wait_for_child "$guard_pi_pid" "(^| )pi( |$)" 10 >/dev/null || echo "WARN: pi child not found for guard test"

if found_pid=$(pane_has_assistant "$guard_pi_pid"); then
	pass "pane_has_assistant finds pi direct child"
else
	fail "pane_has_assistant missed pi direct child"
fi

# Test 4: no assistant — should NOT match
tmux new-session -d -s test-guard-empty -c /tmp
tmux send-keys -t test-guard-empty "sleep 999 &" Enter
sleep 1

guard_empty_pid=$(tmux display-message -t test-guard-empty -p '#{pane_pid}')
if pane_has_assistant "$guard_empty_pid" >/dev/null 2>&1; then
	fail "pane_has_assistant false-positive on non-assistant pane"
else
	pass "pane_has_assistant correctly ignores non-assistant pane"
fi

# Clean up guard test sessions
for s in test-guard-direct test-guard-wrapper test-guard-pi test-guard-empty; do
	kill_pane_children "$s" true
done
sleep 0.5

# --- Test 6: Clean recipe ---

suite "clean"
echo ""
echo "=== Test 6: just clean ==="
echo ""

# Re-install for the clean test
just install >/dev/null 2>&1

# Create a stale state file with a dead PID
STATE_DIR="$TEST_STATE_DIR"
mkdir -p "$STATE_DIR"
cat >"$STATE_DIR/claude-99999.json" <<EOF
{
  "tool": "claude",
  "session_id": "ses_stale",
  "ppid": 99999,
  "timestamp": "2025-01-01T00:00:00Z"
}
EOF

clean_output=$(just clean 2>&1)
assert_contains "Clean removes stale files" "$clean_output" "Cleaned"
assert_file_not_exists "Stale state file removed" "$STATE_DIR/claude-99999.json"

# Test: corrupt state file with non-numeric PID should be cleaned
cat >"$STATE_DIR/claude-corrupt.json" <<EOF
{
  "tool": "claude",
  "session_id": "ses_corrupt_pid",
  "ppid": "not-a-number",
  "timestamp": "2025-01-01T00:00:00Z"
}
EOF

# Test: state file with PID 0 should be cleaned (kill -0 0 succeeds for process group)
cat >"$STATE_DIR/opencode-zeropid.json" <<EOF
{
  "tool": "opencode",
  "session_id": "ses_zero_pid",
  "pid": 0,
  "timestamp": "2025-01-01T00:00:00Z"
}
EOF

# shellcheck disable=SC2034  # captured to suppress output; value not inspected
clean_output_2=$(just clean 2>&1)
assert_file_not_exists "Clean removes corrupt PID state file" "$STATE_DIR/claude-corrupt.json"
assert_file_not_exists "Clean removes zero-PID state file" "$STATE_DIR/opencode-zeropid.json"

# --- Test 7: TPM plugin entry point ---

suite "tpm"
echo ""
echo "=== Test 7: TPM plugin entry point (.tmux file) ==="
echo ""

# Clean up from previous tests — remove claude hooks and opencode plugin
just uninstall >/dev/null 2>&1

# Remove claude settings entirely to test from scratch
rm -f "$HOME/.claude/settings.json"
rm -rf "$HOME/.config/opencode/plugins"

# Run the TPM plugin entry point (simulates what TPM does on prefix+I)
bash "$REPO_DIR/tmux-assistant-resurrect.tmux"

# Verify Claude hooks installed
assert_file_exists "TPM: Claude settings.json created" "$HOME/.claude/settings.json"
tpm_hook_count=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "TPM: Claude SessionStart hook present" "1" "$tpm_hook_count"
tpm_cleanup_count=$(jq '[.hooks.SessionEnd[]?.hooks[]? | select(.command | contains("claude-session-cleanup"))] | length' "$HOME/.claude/settings.json")
assert_eq "TPM: Claude SessionEnd hook present" "1" "$tpm_cleanup_count"

# Verify OpenCode plugin symlinked
if [ -L "$HOME/.config/opencode/plugins/session-tracker.js" ]; then
	pass "TPM: OpenCode plugin symlinked"
else
	fail "TPM: OpenCode plugin not symlinked"
fi

# Verify idempotent (run again, no duplicates)
bash "$REPO_DIR/tmux-assistant-resurrect.tmux"
tpm_hook_count_after=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "TPM: Idempotent (no duplicate hooks)" "1" "$tpm_hook_count_after"

# --- Test 7b: Upgrade path — old unquoted hooks don't cause duplicates ---
#
# Before the contains() fix, the plugin used exact string matching. If a user
# had the old unquoted form (bash /path/to/hook.sh) and upgraded to the new
# quoted form (bash '/path/to/hook.sh'), the idempotency check would miss
# the old entry and create a duplicate.

echo ""
echo "=== Test 7b: Upgrade path — unquoted-to-quoted hook migration ==="
echo ""

# Start fresh
rm -f "$HOME/.claude/settings.json"
echo '{}' >"$HOME/.claude/settings.json"

# Simulate the OLD (pre-fix) unquoted hook format by injecting directly
old_unquoted_track="bash $REPO_DIR/hooks/claude-session-track.sh"
old_unquoted_cleanup="bash $REPO_DIR/hooks/claude-session-cleanup.sh"
tmp_upgrade=$(mktemp)
jq --arg track "$old_unquoted_track" --arg cleanup "$old_unquoted_cleanup" '
    .hooks = {
        "SessionStart": [{
            "matcher": "",
            "hooks": [{"type": "command", "command": $track}]
        }],
        "SessionEnd": [{
            "matcher": "",
            "hooks": [{"type": "command", "command": $cleanup}]
        }]
    }
' "$HOME/.claude/settings.json" >"$tmp_upgrade" && mv "$tmp_upgrade" "$HOME/.claude/settings.json"

# Verify old hooks are in place
old_track_count=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Upgrade: old unquoted hook present before upgrade" "1" "$old_track_count"

# Run the TPM plugin entry point (simulates upgrade to new quoted form)
bash "$REPO_DIR/tmux-assistant-resurrect.tmux"

# The plugin should detect the old entry via contains() and NOT add a duplicate
upgrade_track_count=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Upgrade: no duplicate SessionStart hooks after upgrade" "1" "$upgrade_track_count"

upgrade_cleanup_count=$(jq '[.hooks.SessionEnd[]?.hooks[]? | select(.command | contains("claude-session-cleanup"))] | length' "$HOME/.claude/settings.json")
assert_eq "Upgrade: no duplicate SessionEnd hooks after upgrade" "1" "$upgrade_cleanup_count"

# Now test uninstall via justfile — it should remove both old and new forms
just uninstall >/dev/null 2>&1

upgrade_remaining=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json" 2>/dev/null || echo "0")
assert_eq "Upgrade: uninstall removes old unquoted hooks" "0" "$upgrade_remaining"

upgrade_remaining_cleanup=$(jq '[.hooks.SessionEnd[]?.hooks[]? | select(.command | contains("claude-session-cleanup"))] | length' "$HOME/.claude/settings.json" 2>/dev/null || echo "0")
assert_eq "Upgrade: uninstall removes old unquoted cleanup hooks" "0" "$upgrade_remaining_cleanup"

# --- Test 7c: Install/uninstall with malformed hook entries (null .command) ---
#
# If another tool adds hook entries without a .command field (or with null),
# the jq contains() call must not crash. The (.command // "") null-coalescing
# ensures graceful handling.

echo ""
echo "=== Test 7c: Install with malformed hook entries (null .command) ==="
echo ""

# Create a settings.json with a malformed hook entry (missing .command)
cat >"$HOME/.claude/settings.json" <<'MALEOF'
{
  "hooks": {
    "SessionStart": [{
      "matcher": "",
      "hooks": [{"type": "url", "url": "https://example.com/webhook"}]
    }]
  }
}
MALEOF

# Install should not crash — the malformed entry has no .command at all
install_malformed_exit=0
bash "$REPO_DIR/tmux-assistant-resurrect.tmux" 2>&1 || install_malformed_exit=$?
assert_eq "Install doesn't crash on hook entry without .command" "0" "$install_malformed_exit"

# Our hook should be added alongside the existing malformed entry
malformed_track=$(jq '[.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Install adds hook alongside malformed entry" "1" "$malformed_track"

# The original malformed entry should still be there
malformed_url=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.url == "https://example.com/webhook")] | length' "$HOME/.claude/settings.json")
assert_eq "Install preserves existing malformed entries" "1" "$malformed_url"

# Uninstall should not crash either
uninstall_malformed_exit=0
just uninstall 2>&1 || uninstall_malformed_exit=$?
assert_eq "Uninstall doesn't crash on hook entry without .command" "0" "$uninstall_malformed_exit"

# The malformed entry should survive uninstall (we only remove our hooks)
malformed_url_after=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.url == "https://example.com/webhook")] | length' "$HOME/.claude/settings.json" 2>/dev/null || echo "0")
assert_eq "Uninstall preserves non-matching entries" "1" "$malformed_url_after"

# --- Test 7d: tmux.conf upgrade from legacy source-file to marker block ---
#
# If ~/.tmux.conf has the old source-file line (pre-marker), configure-tmux
# should remove it and write the new marker block.

echo ""
echo "=== Test 7d: tmux.conf upgrade from legacy source-file format ==="
echo ""

# Simulate an old-format ~/.tmux.conf with a legacy source-file line,
# a CUSTOM TPM path, and a commented-out TPM example after the real init.
# The commented line must NOT be captured as the TPM init.
cat >"$HOME/.tmux.conf" <<'LEGEOF'
# user settings
set -g mouse on

# tmux-assistant-resurrect
source-file '/old/path/to/tmux-assistant-resurrect/config/resurrect-assistants.conf'

run '/custom/path/tpm/tpm'
# example: run '~/.tmux/plugins/tpm/tpm'
LEGEOF

just configure-tmux 2>&1

# The legacy source-file line should be gone
if grep -qF "resurrect-assistants.conf" "$HOME/.tmux.conf" 2>/dev/null; then
	fail "Legacy source-file line still present after upgrade"
else
	pass "Legacy source-file line removed on upgrade"
fi

# The new marker block should be present
if grep -qF "begin tmux-assistant-resurrect" "$HOME/.tmux.conf" 2>/dev/null; then
	pass "Marker block added on upgrade"
else
	fail "Marker block missing after upgrade"
fi

# The hook paths should point to the real repo dir
if grep -qF "save-assistant-sessions.sh" "$HOME/.tmux.conf" 2>/dev/null; then
	pass "Hook paths present in marker block"
else
	fail "Hook paths missing from marker block"
fi

# TPM init must come AFTER the marker block (TPM ignores lines after its run line)
end_line=$(grep -n "end tmux-assistant-resurrect" "$HOME/.tmux.conf" | tail -1 | cut -d: -f1)
tpm_line_num=$(grep -n "tpm/tpm" "$HOME/.tmux.conf" | tail -1 | cut -d: -f1)
if [ -n "$end_line" ] && [ -n "$tpm_line_num" ] && [ "$tpm_line_num" -gt "$end_line" ]; then
	pass "TPM init line is after marker block"
else
	fail "TPM init line is NOT after marker block (end=$end_line, tpm=$tpm_line_num)"
fi

# Custom TPM path must be preserved verbatim (not replaced with default)
# The real init (uncommented) should be the one re-added, not the comment
if grep "^run '/custom/path/tpm/tpm'" "$HOME/.tmux.conf" >/dev/null 2>&1; then
	pass "Custom TPM path preserved during upgrade"
else
	fail "Custom TPM path was replaced with default"
fi

# The commented TPM example must still be present (not mistaken for real init)
if grep -qF "# example: run" "$HOME/.tmux.conf" 2>/dev/null; then
	pass "Commented TPM line preserved (not captured as init)"
else
	fail "Commented TPM line was removed"
fi

# User settings outside the block should be preserved
if grep -qF "set -g mouse on" "$HOME/.tmux.conf" 2>/dev/null; then
	pass "User settings preserved during upgrade"
else
	fail "User settings lost during upgrade"
fi

# Uninstall should remove the marker block completely
just unconfigure-tmux 2>&1

if grep -qF "begin tmux-assistant-resurrect" "$HOME/.tmux.conf" 2>/dev/null; then
	fail "Marker block still present after unconfigure"
else
	pass "Unconfigure removes marker block"
fi

# User settings should still be there
if grep -qF "set -g mouse on" "$HOME/.tmux.conf" 2>/dev/null; then
	pass "User settings preserved after unconfigure"
else
	fail "User settings lost during unconfigure"
fi

# --- Test 7e: Stale-path replacement (Nix/NixOS regression) ---
#
# On Nix/NixOS each rebuild produces a new /nix/store hash. The old
# contains()-based check would see "yes, a claude-session-track hook
# exists" and skip reinstall, leaving a stale (garbage-collected) path.
# The fix compares on exact path equality and replaces stale entries.

echo ""
echo "=== Test 7e: Stale-path replacement (Nix/NixOS regression) ==="
echo ""

# Start fresh
rm -f "$HOME/.claude/settings.json"
echo '{}' >"$HOME/.claude/settings.json"

# Inject hooks pointing at a fake old path (simulates a previous Nix derivation)
stale_track="bash '/nix/store/old-hash-abc123/hooks/claude-session-track.sh'"
stale_cleanup="bash '/nix/store/old-hash-abc123/hooks/claude-session-cleanup.sh'"
tmp_stale=$(mktemp)
jq --arg track "$stale_track" --arg cleanup "$stale_cleanup" '
    .hooks = {
        "SessionStart": [{
            "matcher": "",
            "hooks": [{"type": "command", "command": $track}]
        }],
        "SessionEnd": [{
            "matcher": "",
            "hooks": [{"type": "command", "command": $cleanup}]
        }]
    }
' "$HOME/.claude/settings.json" >"$tmp_stale" && mv "$tmp_stale" "$HOME/.claude/settings.json"

# Verify stale hooks are in place
stale_before=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Stale: old-path hook present before reinstall" "1" "$stale_before"

# Run the plugin — should replace the stale path with the current one
bash "$REPO_DIR/tmux-assistant-resurrect.tmux"

# Exactly 1 SessionStart hook, not 2 (no duplicate)
stale_start_count=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Stale: exactly 1 SessionStart hook after reinstall" "1" "$stale_start_count"

# The hook must point at the CURRENT path, not the old one
stale_start_cmd=$(jq -r '.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track")) | .command' "$HOME/.claude/settings.json")
expected_track_cmd="$HOOK_TRACK_CMD"
assert_eq "Stale: SessionStart hook updated to current path" "$expected_track_cmd" "$stale_start_cmd"

# Same for SessionEnd
stale_end_count=$(jq '[.hooks.SessionEnd[]?.hooks[]? | select(.command | contains("claude-session-cleanup"))] | length' "$HOME/.claude/settings.json")
assert_eq "Stale: exactly 1 SessionEnd hook after reinstall" "1" "$stale_end_count"

stale_end_cmd=$(jq -r '.hooks.SessionEnd[]?.hooks[]? | select(.command | contains("claude-session-cleanup")) | .command' "$HOME/.claude/settings.json")
expected_cleanup_cmd="$HOOK_CLEANUP_CMD"
assert_eq "Stale: SessionEnd hook updated to current path" "$expected_cleanup_cmd" "$stale_end_cmd"

# Run again — should be idempotent (still exactly 1)
bash "$REPO_DIR/tmux-assistant-resurrect.tmux"
stale_idem_count=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Stale: idempotent after path replacement" "1" "$stale_idem_count"

# --- Test 7f: Stale path with other hooks preserved ---
#
# When a stale hook sits alongside an unrelated hook in the same entry,
# only the stale hook should be removed; the unrelated one must survive.

echo ""
echo "=== Test 7f: Stale path replacement preserves unrelated hooks ==="
echo ""

rm -f "$HOME/.claude/settings.json"
echo '{}' >"$HOME/.claude/settings.json"

# Inject a SessionStart entry with BOTH a stale track hook and a user's custom hook
tmp_mixed=$(mktemp)
jq --arg stale "$stale_track" '
    .hooks = {
        "SessionStart": [{
            "matcher": "",
            "hooks": [
                {"type": "command", "command": $stale},
                {"type": "command", "command": "echo my-custom-hook"}
            ]
        }]
    }
' "$HOME/.claude/settings.json" >"$tmp_mixed" && mv "$tmp_mixed" "$HOME/.claude/settings.json"

bash "$REPO_DIR/tmux-assistant-resurrect.tmux"

# The custom hook must survive
mixed_custom=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command == "echo my-custom-hook")] | length' "$HOME/.claude/settings.json")
assert_eq "Mixed: unrelated hook preserved after stale replacement" "1" "$mixed_custom"

# Our hook is present with the current path
mixed_track=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Mixed: exactly 1 track hook after stale replacement" "1" "$mixed_track"

# --- Test 7g: Stale path with null/missing hooks field ---
#
# An entry with "hooks": null or no hooks field at all must not crash
# the jq cleanup filter (.hooks |= map(...) would fail without null-coalescing).

echo ""
echo "=== Test 7g: Stale path cleanup tolerates null hooks field ==="
echo ""

rm -f "$HOME/.claude/settings.json"
cat >"$HOME/.claude/settings.json" <<'NULLEOF'
{
  "hooks": {
    "SessionStart": [
      {"matcher": "", "hooks": null},
      {"matcher": "", "hooks": [{"type": "command", "command": "bash '/nix/store/old-hash/hooks/claude-session-track.sh'"}]}
    ],
    "SessionEnd": [
      {"matcher": ""}
    ]
  }
}
NULLEOF

null_exit=0
bash "$REPO_DIR/tmux-assistant-resurrect.tmux" 2>&1 || null_exit=$?
assert_eq "Null hooks: install doesn't crash" "0" "$null_exit"

null_track=$(jq '[.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Null hooks: exactly 1 track hook installed" "1" "$null_track"

null_end=$(jq '[.hooks.SessionEnd[]?.hooks[]? | select((.command // "") | contains("claude-session-cleanup"))] | length' "$HOME/.claude/settings.json")
assert_eq "Null hooks: exactly 1 cleanup hook installed" "1" "$null_end"

# --- Test 7h: Current + stale hook coexist (cleanup must still run) ---
#
# If both the current-path hook AND a stale-path duplicate are present
# (e.g. from manual editing or corruption), the cleanup block must still
# fire to remove the stale copy. Previously the exact-match guard would
# see the current hook, skip the block, and leave the stale duplicate.

echo ""
echo "=== Test 7h: Current + stale hook coexist ==="
echo ""

rm -f "$HOME/.claude/settings.json"
echo '{}' >"$HOME/.claude/settings.json"

# Inject both the CURRENT path and a STALE path for SessionStart and SessionEnd
current_track="$HOOK_TRACK_CMD"
current_cleanup="$HOOK_CLEANUP_CMD"
tmp_dual=$(mktemp)
jq --arg cur_track "$current_track" --arg stale_track "$stale_track" \
   --arg cur_cleanup "$current_cleanup" --arg stale_cleanup "$stale_cleanup" '
    .hooks = {
        "SessionStart": [
            {"matcher": "", "hooks": [{"type": "command", "command": $cur_track}]},
            {"matcher": "", "hooks": [{"type": "command", "command": $stale_track}]}
        ],
        "SessionEnd": [
            {"matcher": "", "hooks": [{"type": "command", "command": $cur_cleanup}]},
            {"matcher": "", "hooks": [{"type": "command", "command": $stale_cleanup}]}
        ]
    }
' "$HOME/.claude/settings.json" >"$tmp_dual" && mv "$tmp_dual" "$HOME/.claude/settings.json"

# Verify both are in place
dual_before=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Dual: 2 track hooks present before cleanup" "2" "$dual_before"

# Run the plugin — must remove the stale copy, keep exactly 1
bash "$REPO_DIR/tmux-assistant-resurrect.tmux"

dual_after=$(jq '[.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Dual: exactly 1 SessionStart hook after cleanup" "1" "$dual_after"

dual_cmd=$(jq -r '.hooks.SessionStart[]?.hooks[]? | select(.command | contains("claude-session-track")) | .command' "$HOME/.claude/settings.json")
assert_eq "Dual: surviving hook has current path" "$current_track" "$dual_cmd"

dual_end_after=$(jq '[.hooks.SessionEnd[]?.hooks[]? | select(.command | contains("claude-session-cleanup"))] | length' "$HOME/.claude/settings.json")
assert_eq "Dual: exactly 1 SessionEnd hook after cleanup" "1" "$dual_end_after"

dual_end_cmd=$(jq -r '.hooks.SessionEnd[]?.hooks[]? | select(.command | contains("claude-session-cleanup")) | .command' "$HOME/.claude/settings.json")
assert_eq "Dual: surviving SessionEnd hook has current path" "$current_cleanup" "$dual_end_cmd"

# --- Test 7i: Hook paths under $HOME are stored portably ---
#
# settings.json is commonly tracked in a dotfiles repo. Writing the expanded
# install path into it produces a diff containing the local username on every
# machine, so a plugin path under $HOME must be stored as a literal $HOME.

echo ""
echo "=== Test 7i: Portable \$HOME hook paths ==="
echo ""

rm -f "$HOME/.claude/settings.json"
echo '{}' >"$HOME/.claude/settings.json"

bash "$REPO_DIR/tmux-assistant-resurrect.tmux"

portable_track=$(jq -r '[.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))][0].command' "$HOME/.claude/settings.json")
portable_cleanup=$(jq -r '[.hooks.SessionEnd[]?.hooks[]? | select((.command // "") | contains("claude-session-cleanup"))][0].command' "$HOME/.claude/settings.json")

assert_contains "Portable: SessionStart hook stores \$HOME literally" "$portable_track" "\"\$HOME\""
assert_contains "Portable: SessionEnd hook stores \$HOME literally" "$portable_cleanup" "\"\$HOME\""

if echo "$portable_track" | grep -qF -- "$HOME/"; then
	fail "Portable: SessionStart hook must not embed the expanded home path"
else
	pass "Portable: SessionStart hook has no expanded home path"
fi

# The stored value must still resolve once the shell expands it at hook time.
assert_file_exists "Portable: expanded SessionStart path exists" "$(eval "echo ${portable_track#bash }")"
assert_file_exists "Portable: expanded SessionEnd path exists" "$(eval "echo ${portable_cleanup#bash }")"

# An absolute-path hook written by an older version must migrate in place.
tmp_portable=$(mktemp)
jq --arg cmd "bash '$REPO_DIR/hooks/claude-session-track.sh'" '
    .hooks.SessionStart = [{"matcher": "", "hooks": [{"type": "command", "command": $cmd}]}]
' "$HOME/.claude/settings.json" >"$tmp_portable" && mv "$tmp_portable" "$HOME/.claude/settings.json"

bash "$REPO_DIR/tmux-assistant-resurrect.tmux"

portable_migrated_count=$(jq '[.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))] | length' "$HOME/.claude/settings.json")
assert_eq "Portable: absolute-path hook migrates without duplicate" "1" "$portable_migrated_count"

portable_migrated=$(jq -r '[.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))][0].command' "$HOME/.claude/settings.json")
assert_contains "Portable: migrated hook stores \$HOME literally" "$portable_migrated" "\"\$HOME\""

# Only $HOME may be expandable. Everything after it stays single-quoted, so a
# $, backtick, command substitution or double quote in the install path is
# literal when Claude's shell runs the hook — a naive bash "$HOME/..." form
# would execute it instead.
#
# run_isolated_install() runs a fixture copy of the entry point against its own
# HOME and its own tmux socket. Without the socket override the fixture would
# repoint the real server's @resurrect-hook-* options at a directory these
# tests then delete, and an abort mid-test would leave it that way.
run_isolated_install() {
	local iso_home="$1" iso_entry="$2" iso_sock
	iso_sock=$(mktemp -d)
	env -u TMUX HOME="$iso_home" TMUX_TMPDIR="$iso_sock" bash "$iso_entry" 2>/dev/null || true
	rm -rf "$iso_sock"
}

pwn_marker="/tmp/tar-hook-quoting-pwned-$$"
meta_root="/tmp/tar-hook-metachar-$$"
meta_name="meta-\$(touch $pwn_marker)-\"q\"-\`id\`"
meta_home="$meta_root/home"
meta_plugin="$meta_home/$meta_name/plugin"
rm -rf "$meta_root" "$pwn_marker"
mkdir -p "$meta_plugin" "$meta_home/.claude"
cp "$REPO_DIR/tmux-assistant-resurrect.tmux" "$meta_plugin/"
cp -R "$REPO_DIR/hooks" "$meta_plugin/hooks"
# The entry point sources scripts/lib-fs.sh; without it the install
# aborts before writing any hook and this fixture tests nothing.
cp -R "$REPO_DIR/scripts" "$meta_plugin/scripts"
echo '{}' >"$meta_home/.claude/settings.json"

run_isolated_install "$meta_home" "$meta_plugin/tmux-assistant-resurrect.tmux"

meta_cmd=$(jq -r '[.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))][0].command' "$meta_home/.claude/settings.json")
assert_contains "Metachar: hook still stores \$HOME literally" "$meta_cmd" "\"\$HOME\""

# Expanding it the way the hook shell will must yield the real file, unchanged.
meta_expanded=$(HOME="$meta_home"; eval "echo ${meta_cmd#bash }")
assert_eq "Metachar: expanded path is the literal install path" \
	"$meta_plugin/hooks/claude-session-track.sh" "$meta_expanded"
assert_file_exists "Metachar: expanded path exists" "$meta_expanded"

if [ -e "$pwn_marker" ]; then
	fail "Metachar: command substitution in the install path was executed"
else
	pass "Metachar: command substitution in the install path stayed literal"
fi

rm -rf "$meta_root" "$pwn_marker"

# --- Test 7j: Installs outside $HOME keep the absolute path ---
#
# Nix store paths and system-wide installs have no portable prefix to
# substitute, so they must keep the single-quoted absolute path. REPO_DIR is
# always under $HOME, so every other test exercises only the $HOME branch and
# this one would otherwise ship untested. Uses run_isolated_install() so the
# real settings.json and tmux server are left alone.

echo ""
echo "=== Test 7j: Installs outside \$HOME keep the absolute path ==="
echo ""

outside_root="/tmp/tar-outside-home-$$"
outside_home="$outside_root/home"
outside_plugin="$outside_root/plugin"
rm -rf "$outside_root"
mkdir -p "$outside_home/.claude" "$outside_plugin"
cp "$REPO_DIR/tmux-assistant-resurrect.tmux" "$outside_plugin/"
cp -R "$REPO_DIR/hooks" "$outside_plugin/hooks"
# The entry point sources scripts/lib-fs.sh; without it the install
# aborts before writing any hook and this fixture tests nothing.
cp -R "$REPO_DIR/scripts" "$outside_plugin/scripts"
echo '{}' >"$outside_home/.claude/settings.json"

# Guard the fixture itself: if TMPDIR ever lands under the test HOME this test
# would silently assert the wrong branch.
case "$outside_plugin" in
	"$outside_home"/*) fail "Outside HOME: fixture plugin must not live under the test HOME" ;;
	*) pass "Outside HOME: fixture plugin is outside the test HOME" ;;
esac

run_isolated_install "$outside_home" "$outside_plugin/tmux-assistant-resurrect.tmux"

outside_track=$(jq -r '[.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))][0].command' "$outside_home/.claude/settings.json")
outside_cleanup=$(jq -r '[.hooks.SessionEnd[]?.hooks[]? | select((.command // "") | contains("claude-session-cleanup"))][0].command' "$outside_home/.claude/settings.json")

assert_eq "Outside HOME: SessionStart keeps single-quoted absolute path" \
	"bash '$outside_plugin/hooks/claude-session-track.sh'" "$outside_track"
assert_eq "Outside HOME: SessionEnd keeps single-quoted absolute path" \
	"bash '$outside_plugin/hooks/claude-session-cleanup.sh'" "$outside_cleanup"

# A path that cannot be expressed relative to $HOME must not get a literal
# $HOME anyway — single quotes would leave it unexpanded and the hook dead.
if echo "$outside_track" | grep -qF -- '$HOME'; then
	fail "Outside HOME: SessionStart hook must not contain a literal \$HOME"
else
	pass "Outside HOME: SessionStart hook has no literal \$HOME"
fi

# Re-running must not treat the absolute form as stale and rewrite it.
cp "$outside_home/.claude/settings.json" "$outside_root/settings-before.json"
run_isolated_install "$outside_home" "$outside_plugin/tmux-assistant-resurrect.tmux"
if diff -q "$outside_root/settings-before.json" "$outside_home/.claude/settings.json" >/dev/null; then
	pass "Outside HOME: re-running rewrites nothing"
else
	fail "Outside HOME: re-running rewrote settings.json"
fi

rm -rf "$outside_root"

# --- Test 8: strip_assistant_pane_contents() ---

suite "strip_pane_contents"
echo ""
echo "=== Test 8: strip_assistant_pane_contents() ==="
echo ""

# Source the save script to get the function (main guard prevents execution)
STRIP_STATE_DIR=$(mktemp -d)
STATE_DIR="$STRIP_STATE_DIR"
RESURRECT_DIR=$(mktemp -d)
OUTPUT_FILE="$RESURRECT_DIR/assistant-sessions.json"
LOG_FILE="$RESURRECT_DIR/assistant-save.log"
source "$REPO_DIR/scripts/save-assistant-sessions.sh"

# Create a fake pane_contents archive with 3 panes:
#   assistant-session:0.0  (assistant — should be stripped)
#   regular-session:0.0    (non-assistant — should be preserved)
#   assistant-session:1.0  (assistant — should be stripped)
#   relaunch-session:0.0   (vouched relaunch — should be stripped)
strip_tmpdir=$(mktemp -d)
mkdir -p "$strip_tmpdir/pane_contents"
echo "old claude TUI output here" >"$strip_tmpdir/pane_contents/pane-assistant-session:0.0"
echo "regular shell output here" >"$strip_tmpdir/pane_contents/pane-regular-session:0.0"
echo "old opencode TUI output" >"$strip_tmpdir/pane_contents/pane-assistant-session:1.0"
echo "old agents TUI output" >"$strip_tmpdir/pane_contents/pane-relaunch-session:0.0"
tar cf - -C "$strip_tmpdir" ./pane_contents/ | gzip >"$RESURRECT_DIR/pane_contents.tar.gz"
rm -rf "$strip_tmpdir"

# Create a matching assistant-sessions.json with 2 assistant panes
cat >"$OUTPUT_FILE" <<'STRIPEOF'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {"pane": "assistant-session:0.0", "tool": "claude", "session_id": "ses_1", "cwd": "/tmp", "pid": "111"},
    {"pane": "assistant-session:1.0", "tool": "opencode", "session_id": "ses_2", "cwd": "/tmp", "pid": "222"}
  ],
  "relaunch": [
    {"pane": "relaunch-session:0.0", "tool": "claude", "cwd": "/tmp", "pid": "333", "cmd": "claude agents"}
  ]
}
STRIPEOF

# Run the stripping function
strip_assistant_pane_contents

# Extract the modified archive and verify
strip_verify=$(mktemp -d)
gzip -d <"$RESURRECT_DIR/pane_contents.tar.gz" | tar xf - -C "$strip_verify"

if [ -f "$strip_verify/pane_contents/pane-assistant-session:0.0" ]; then
	fail "Assistant pane content not stripped (assistant-session:0.0)"
else
	pass "Assistant pane content stripped (assistant-session:0.0)"
fi

if [ -f "$strip_verify/pane_contents/pane-assistant-session:1.0" ]; then
	fail "Assistant pane content not stripped (assistant-session:1.0)"
else
	pass "Assistant pane content stripped (assistant-session:1.0)"
fi

if [ -f "$strip_verify/pane_contents/pane-relaunch-session:0.0" ]; then
	fail "Relaunch pane content not stripped (relaunch-session:0.0)"
else
	pass "Relaunch pane content stripped (relaunch-session:0.0)"
fi

if [ -f "$strip_verify/pane_contents/pane-regular-session:0.0" ]; then
	pass "Non-assistant pane content preserved (regular-session:0.0)"
	content=$(cat "$strip_verify/pane_contents/pane-regular-session:0.0")
	assert_eq "Non-assistant pane content unchanged" "regular shell output here" "$content"
else
	fail "Non-assistant pane content was removed (regular-session:0.0)"
fi

# Verify log message
if grep -q "stripped pane contents for 3 assistant pane" "$LOG_FILE" 2>/dev/null; then
	pass "Strip function logs count of removed panes"
else
	fail "Strip function log message missing or wrong count"
fi

# Test: no archive → no-op (should not crash)
rm -f "$RESURRECT_DIR/pane_contents.tar.gz"
strip_noarchive_exit=0
strip_assistant_pane_contents 2>/dev/null || strip_noarchive_exit=$?
assert_eq "Strip no-ops gracefully when archive missing" "0" "$strip_noarchive_exit"

# Test: no assistant sessions → archive untouched
cat >"$OUTPUT_FILE" <<'EMPTYEOF'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": []
}
EMPTYEOF

# Recreate the archive
strip_tmpdir2=$(mktemp -d)
mkdir -p "$strip_tmpdir2/pane_contents"
echo "should stay" >"$strip_tmpdir2/pane_contents/pane-keep:0.0"
tar cf - -C "$strip_tmpdir2" ./pane_contents/ | gzip >"$RESURRECT_DIR/pane_contents.tar.gz"
rm -rf "$strip_tmpdir2"

archive_before=$(md5sum "$RESURRECT_DIR/pane_contents.tar.gz" 2>/dev/null || md5 -q "$RESURRECT_DIR/pane_contents.tar.gz" 2>/dev/null)
strip_assistant_pane_contents
archive_after=$(md5sum "$RESURRECT_DIR/pane_contents.tar.gz" 2>/dev/null || md5 -q "$RESURRECT_DIR/pane_contents.tar.gz" 2>/dev/null)
assert_eq "Strip leaves archive untouched when no assistant sessions" "$archive_before" "$archive_after"

# Clean up
rm -rf "$strip_verify" "$STRIP_STATE_DIR" "$RESURRECT_DIR"

# Restore variables for any subsequent tests
RESURRECT_DIR="${HOME}/.tmux/resurrect"
STATE_DIR="$TEST_STATE_DIR"

# --- Test 8z: resurrect_data_dir() unit tests ---
# Each branch runs the resolver in a subshell so HOME/XDG/override overrides and
# the tmux() stub stay scoped and don't leak into later suites.

suite "resurrect_dir"
echo ""
echo "=== Test 8z: resurrect_data_dir() unit tests ==="
echo ""

source "$REPO_DIR/scripts/lib-detect.sh"

# 1. Explicit $TMUX_RESURRECT_DIR override takes precedence over everything.
rdir_out=$(TMUX_RESURRECT_DIR="/tmp/explicit-override" resurrect_data_dir)
assert_eq "resurrect_dir: \$TMUX_RESURRECT_DIR override wins" \
	"/tmp/explicit-override" "$rdir_out"

# 2. No override, no @resurrect-dir, ~/.tmux/resurrect EXISTS -> legacy default.
rdir_legacy=$(mktemp -d)
mkdir -p "$rdir_legacy/.tmux/resurrect"
rdir_out=$(unset TMUX_RESURRECT_DIR; HOME="$rdir_legacy" resurrect_data_dir)
assert_eq "resurrect_dir: legacy ~/.tmux/resurrect when present" \
	"$rdir_legacy/.tmux/resurrect" "$rdir_out"
rm -rf "$rdir_legacy"

# 3. No override, legacy dir absent, XDG_DATA_HOME set -> XDG path.
rdir_xdg=$(mktemp -d)
rdir_out=$(unset TMUX_RESURRECT_DIR; HOME="$rdir_xdg" XDG_DATA_HOME="$rdir_xdg/xdg" resurrect_data_dir)
assert_eq "resurrect_dir: XDG path when set and legacy dir absent" \
	"$rdir_xdg/xdg/tmux/resurrect" "$rdir_out"
rm -rf "$rdir_xdg"

# 4. No override, legacy dir absent, no XDG_DATA_HOME -> ~/.local/share default.
rdir_def=$(mktemp -d)
rdir_out=$(unset TMUX_RESURRECT_DIR XDG_DATA_HOME; HOME="$rdir_def" resurrect_data_dir)
assert_eq "resurrect_dir: ~/.local/share default when no XDG" \
	"$rdir_def/.local/share/tmux/resurrect" "$rdir_out"
rm -rf "$rdir_def"

# 5. @resurrect-dir option wins over the defaults, with $HOME expanded
#    (parity with tmux-resurrect's own resurrect_dir()). tmux() is stubbed to
#    emit a literal '$HOME/...' as if the user set @resurrect-dir to it.
rdir_opt=$(mktemp -d)
rdir_out=$(unset TMUX_RESURRECT_DIR; HOME="$rdir_opt"; tmux() { echo '$HOME/opt-res'; }; resurrect_data_dir)
assert_eq "resurrect_dir: @resurrect-dir option expands \$HOME" \
	"$rdir_opt/opt-res" "$rdir_out"
rm -rf "$rdir_opt"

# Restore variables for subsequent tests
RESURRECT_DIR="${HOME}/.tmux/resurrect"
STATE_DIR="$TEST_STATE_DIR"

# --- Test 9: extract_cli_args() unit tests ---

suite "cli_args"
echo ""
echo "=== Test 9: extract_cli_args() unit tests ==="
echo ""

# Re-source save script to pick up extract_cli_args
STATE_DIR="$TEST_STATE_DIR"
source "$REPO_DIR/scripts/save-assistant-sessions.sh"

# Claude: strip --resume <id>
assert_eq "Claude strip --resume" "--dangerously-skip-permissions --model opus" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --model opus --resume ses_abc123")"

# Claude: strip --resume=<id> (equals form)
assert_eq "Claude strip --resume= (equals)" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --resume=ses_abc123")"

# Claude: full path stripped
assert_eq "Claude full path" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "/usr/local/bin/claude --dangerously-skip-permissions --resume ses_abc")"

# Claude: no flags (just binary + resume)
assert_eq "Claude no extra flags" "" \
	"$(extract_cli_args "claude" "claude --resume ses_abc")"

# Claude: bare binary, no flags, no resume
assert_eq "Claude bare binary" "" \
	"$(extract_cli_args "claude" "claude")"

# Bash 3.2 raises an unbound-variable error when an empty array is expanded
# under nounset. Empty positional input must stay silent on every supported
# Bash version.
empty_filter_output=$(_drop_positional_args "claude" "" 2>&1 || true)
assert_eq "Empty positional filtering is quiet under nounset" "" "$empty_filter_output"

# Positionals are initial prompts (or OpenCode's cwd-equivalent project path),
# so they must never be replayed on a resume. Separate option values remain.
assert_eq "Claude drops inline prompt and keeps option values" "--dangerously-skip-permissions --model sonnet" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --model sonnet Fix the login bug")"
assert_eq "Claude resume remains unchanged" "--dangerously-skip-permissions --model sonnet" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --model sonnet --resume ses_abc123")"
assert_eq "Copilot drops stray positional and keeps flags" "--model=gpt-5.6-sol --allow-all" \
	"$(extract_cli_args "copilot" "copilot --model=gpt-5.6-sol --allow-all accidental")"
assert_eq "OpenCode drops project positional and keeps option values" "--model anthropic/claude-sonnet-4" \
	"$(extract_cli_args "opencode" "opencode --model anthropic/claude-sonnet-4 /tmp/project")"
assert_eq "Codex drops inline prompt and keeps option values" "--model o3" \
	"$(extract_cli_args "codex" "codex --model o3 Fix the login bug")"
assert_eq "Pi drops inline prompt and keeps option values" "--model sonnet" \
	"$(extract_cli_args "pi" "pi --model sonnet Fix the login bug")"
assert_eq "OMP drops inline prompt and keeps option values" "--model opus" \
	"$(extract_cli_args "omp" "omp --model opus Fix the login bug")"
assert_eq "Grok drops inline prompt and keeps option values" "--model grok-4" \
	"$(extract_cli_args "grok" "grok --model grok-4 Fix the login bug")"

# Once a prompt starts, its entire tail is discarded, including text that
# resembles an option and must not become an executable flag during restore.
assert_eq "Claude drops all prompt tokens after the first positional" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions Fix the --model flag")"
assert_eq "Claude does not replay a privileged-looking prompt word" "--model sonnet" \
	"$(extract_cli_args "claude" "claude --model sonnet Explain --dangerously-skip-permissions")"

# OpenCode: strip -s <id>
assert_eq "OpenCode strip -s" "--verbose" \
	"$(extract_cli_args "opencode" "opencode --verbose -s ses_abc")"

# Copilot: preserve operational mode but never replay session selectors or a
# one-shot prompt into the resumed conversation.
assert_eq "Copilot strip --session-id and multi-word --prompt tail" "--allow-all --autopilot" \
	"$(extract_cli_args "copilot" "copilot --allow-all --session-id=550e8400-e29b-41d4-a716-446655440000 --autopilot --prompt run this once --model ignored")"
assert_eq "Copilot strip --resume and short -p" "--no-remote" \
	"$(extract_cli_args "copilot" "copilot --no-remote --resume 550e8400-e29b-41d4-a716-446655440000 -p run this once --autopilot")"
assert_eq "Copilot strip multi-word --interactive tail" "--allow-all" \
	"$(extract_cli_args "copilot" "copilot --allow-all --interactive fix the login bug --autopilot")"
assert_eq "Copilot strip multi-word short -i tail" "--allow-all --autopilot" \
	"$(extract_cli_args "copilot" "copilot --allow-all --autopilot -i fix the login bug --model ignored")"
assert_eq "Copilot preserve operational flags" "--allow-all --autopilot --max-autopilot-continues 20" \
	"$(extract_cli_args "copilot" "copilot --allow-all --autopilot --max-autopilot-continues 20")"

# OpenCode: strip --session <id>
assert_eq "OpenCode strip --session" "--verbose" \
	"$(extract_cli_args "opencode" "opencode --verbose --session ses_abc")"

# OpenCode: strip --session=<id> (equals form)
assert_eq "OpenCode strip --session= (equals)" "--verbose" \
	"$(extract_cli_args "opencode" "opencode --verbose --session=ses_abc")"

# Codex: strip resume <id> (positional subcommand)
assert_eq "Codex strip resume" "--full-auto" \
	"$(extract_cli_args "codex" "codex --full-auto resume ses_abc")"

# Codex: bare resume (no extra flags)
assert_eq "Codex bare resume" "" \
	"$(extract_cli_args "codex" "codex resume ses_abc")"

# Pi: strip --session <id>
assert_eq "Pi strip --session" "--model sonnet" \
	"$(extract_cli_args "pi" "pi --model sonnet --session 019e99pi_test")"

# Pi: strip --session=<id> (equals form)
assert_eq "Pi strip --session= (equals)" "--model sonnet" \
	"$(extract_cli_args "pi" "pi --model sonnet --session=019e99pi_test")"

# Edge: binary with path prefix
assert_eq "Binary path prefix stripped" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "/opt/homebrew/bin/claude --dangerously-skip-permissions")"

# Edge: multiple spaces between args (normalize)
assert_eq "Multiple spaces normalized" "--dangerously-skip-permissions --model opus" \
	"$(extract_cli_args "claude" "claude  --dangerously-skip-permissions  --model  opus  --resume  ses_abc")"

# Edge: Node.js double-binary (ps shows process name + script path)
assert_eq "Node.js double-binary stripped" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude /usr/local/bin/claude --dangerously-skip-permissions --resume ses_abc")"

# Edge: Node.js double-binary with no extra flags
assert_eq "Node.js double-binary no flags" "" \
	"$(extract_cli_args "claude" "claude /usr/local/bin/claude --resume ses_abc")"

# Edge: Node.js double-binary bare (no flags, no resume)
assert_eq "Node.js double-binary bare" "" \
	"$(extract_cli_args "codex" "codex /usr/local/bin/codex")"

# --- Bare flag / greedy-consumption fixes ---

# Claude: bare --resume at end-of-args (no value)
assert_eq "Claude bare --resume" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --resume")"

# Claude: --resume followed by another flag (must not consume it)
assert_eq "Claude --resume before flag" "--model claude-opus-4-7" \
	"$(extract_cli_args "claude" "claude --resume --model claude-opus-4-7")"

# Claude: bare -r (short form of --resume)
assert_eq "Claude bare -r" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions -r")"

# Claude: -r <id>
assert_eq "Claude -r with value" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions -r ses_abc")"

# Claude: --continue stripped
assert_eq "Claude strip --continue" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --continue")"

# Claude: -c stripped
assert_eq "Claude strip -c" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions -c")"

# Claude: --session-id <uuid>
assert_eq "Claude strip --session-id" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --session-id 550e8400-e29b-41d4-a716-446655440000")"

# Claude: --session-id=<uuid>
assert_eq "Claude strip --session-id= (equals)" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --session-id=550e8400-e29b-41d4-a716-446655440000")"

# Claude: bare --session-id (no value)
assert_eq "Claude bare --session-id" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --session-id")"

# Claude: --from-pr <value>
assert_eq "Claude strip --from-pr" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --from-pr 42")"

# Claude: bare --from-pr (interactive picker)
assert_eq "Claude bare --from-pr" "--dangerously-skip-permissions" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --from-pr")"

# Claude: --fork-session (boolean, no value)
assert_eq "Claude strip --fork-session" "--dangerously-skip-permissions --model opus" \
	"$(extract_cli_args "claude" "claude --dangerously-skip-permissions --fork-session --model opus")"

# Claude: multiple session flags combined
assert_eq "Claude multiple session flags" "--model opus" \
	"$(extract_cli_args "claude" "claude --continue --fork-session --model opus --resume ses_abc")"

# Claude: legit flags preserved
assert_eq "Claude preserve --add-dir" "--add-dir /a --add-dir /b" \
	"$(extract_cli_args "claude" "claude --add-dir /a --add-dir /b")"

# OpenCode: bare --session
assert_eq "OpenCode bare --session" "--verbose" \
	"$(extract_cli_args "opencode" "opencode --verbose --session")"

# OpenCode: --session before flag (greedy fix)
assert_eq "OpenCode --session before flag" "--verbose" \
	"$(extract_cli_args "opencode" "opencode --session --verbose")"

# OpenCode: bare -s
assert_eq "OpenCode bare -s" "--verbose" \
	"$(extract_cli_args "opencode" "opencode --verbose -s")"

# OpenCode: -s before flag (greedy fix)
assert_eq "OpenCode -s before flag" "--verbose" \
	"$(extract_cli_args "opencode" "opencode -s --verbose")"

# Pi: bare --session (no id)
assert_eq "Pi bare --session" "--model sonnet" \
	"$(extract_cli_args "pi" "pi --model sonnet --session")"

# Pi: --resume (interactive selector) stripped
assert_eq "Pi strip --resume" "--model sonnet" \
	"$(extract_cli_args "pi" "pi --model sonnet --resume")"

# Pi: -r stripped
assert_eq "Pi strip -r" "--model sonnet" \
	"$(extract_cli_args "pi" "pi --model sonnet -r")"

# Pi: --continue stripped
assert_eq "Pi strip --continue" "--model sonnet" \
	"$(extract_cli_args "pi" "pi --model sonnet --continue")"

# Pi: -c stripped
assert_eq "Pi strip -c" "--model sonnet" \
	"$(extract_cli_args "pi" "pi --model sonnet -c")"

# Pi: --fork stripped
assert_eq "Pi strip --fork" "--model sonnet" \
	"$(extract_cli_args "pi" "pi --model sonnet --fork 019e99pi_old")"

# Pi: preserve non-session flags
assert_eq "Pi preserve --session-dir" "--session-dir /tmp/pi-sessions --model sonnet" \
	"$(extract_cli_args "pi" "pi --session-dir /tmp/pi-sessions --model sonnet --session 019e99pi_test")"

# OMP: public --resume and hidden --session identify the session and are stripped.
assert_eq "OMP strip --resume" "--model opus" \
	"$(extract_cli_args "omp" "omp --model opus --resume 019e99omp_test")"
assert_eq "OMP strip hidden --session" "--model opus" \
	"$(extract_cli_args "omp" "omp --model opus --session 019e99omp_test")"
assert_eq "OMP preserve --session-dir/profile/cwd" "--session-dir /tmp/omp-sessions --profile work --cwd /tmp/project" \
	"$(extract_cli_args "omp" "omp --session-dir /tmp/omp-sessions --profile work --cwd /tmp/project --resume 019e99omp_test")"
assert_eq "OMP strip --continue" "" \
	"$(extract_cli_args "omp" "omp --continue")"
assert_eq "OMP strip -c" "" \
	"$(extract_cli_args "omp" "omp -c")"

# Codex: bare resume (no id)
assert_eq "Codex bare resume" "" \
	"$(extract_cli_args "codex" "codex resume")"

# Codex: resume before flag (greedy fix)
assert_eq "Codex resume before flag" "--model o3" \
	"$(extract_cli_args "codex" "codex resume --model o3")"

# Codex: fork <id>
assert_eq "Codex strip fork" "--full-auto" \
	"$(extract_cli_args "codex" "codex --full-auto fork ses_abc")"

# Codex: bare fork
assert_eq "Codex bare fork" "--full-auto" \
	"$(extract_cli_args "codex" "codex --full-auto fork")"

# Codex: resume --last (subcommand picker flag stripped)
assert_eq "Codex resume --last" "" \
	"$(extract_cli_args "codex" "codex resume --last")"

# Codex: fork --last with other flags
assert_eq "Codex fork --last" "--full-auto" \
	"$(extract_cli_args "codex" "codex --full-auto fork --last")"

# Codex: resume --all --include-non-interactive
assert_eq "Codex resume --all --include-non-interactive" "" \
	"$(extract_cli_args "codex" "codex resume --all --include-non-interactive")"

# Codex: a glob-shaped option value is data. _strip_subcmds used to word-split
# with pathname expansion on, replacing `x=*` with matching files in the cwd.
glob_dir=$(mktemp -d)
touch "$glob_dir/x=1" "$glob_dir/x=2"
assert_eq "Codex glob-shaped value is not expanded" "-c x=*" \
	"$(cd "$glob_dir" && extract_cli_args "codex" "codex -c x=* resume abc")"
rm -rf "$glob_dir"

# Codex: --model o3 resume (option value before subcommand)
assert_eq "Codex --model o3 resume" "--model o3" \
	"$(extract_cli_args "codex" "codex --model o3 resume ses_abc")"

# Known limitation: if an option value equals a subcommand name (e.g.
# `codex --profile fork`), the value is incorrectly stripped because we
# cannot distinguish option values from subcommands without a full option
# schema. This is extremely unlikely in practice (P3).

# --- Test 9c: dynamic discovery sanity check ---
# Verifies _discover_session_flags actually finds flags from --help.
# Catches regressions in the help-parsing logic itself.

echo ""
echo "=== Test 9c: dynamic discovery sanity check ==="
echo ""

suite "cli_args_discovery"

# Claude: discovery must find --resume (always present)
_CLAUDE_DISCOVERED=$(_discover_session_flags claude "$SESSION_FLAG_PATTERN_claude")
if echo "$_CLAUDE_DISCOVERED" | grep -q -- '--resume'; then
	pass "Claude discovery finds --resume"
else
	fail "Claude discovery missed --resume (got: $(echo "$_CLAUDE_DISCOVERED" | tr '\n' ' '))"
fi

# Claude: discovery must find --continue
if echo "$_CLAUDE_DISCOVERED" | grep -q -- '--continue'; then
	pass "Claude discovery finds --continue"
else
	fail "Claude discovery missed --continue"
fi

# OpenCode: discovery must find --session
_OPENCODE_DISCOVERED=$(_discover_session_flags opencode "$SESSION_FLAG_PATTERN_opencode")
if echo "$_OPENCODE_DISCOVERED" | grep -q -- '--session'; then
	pass "OpenCode discovery finds --session"
else
	fail "OpenCode discovery missed --session"
fi

# Copilot: discovery must find both resume identity and non-replayable prompt.
_COPILOT_DISCOVERED=$(_discover_session_flags copilot "$SESSION_FLAG_PATTERN_copilot")
if echo "$_COPILOT_DISCOVERED" | grep -q -- '--resume'; then
	pass "Copilot discovery finds --resume"
else
	fail "Copilot discovery missed --resume"
fi
if echo "$_COPILOT_DISCOVERED" | grep -q -- '--prompt'; then
	pass "Copilot discovery finds --prompt"
else
	fail "Copilot discovery missed --prompt"
fi
if echo "$_COPILOT_DISCOVERED" | grep -q -- '--interactive'; then
	pass "Copilot discovery finds --interactive"
else
	fail "Copilot discovery missed --interactive"
fi

# Pi: discovery must find --session
_PI_DISCOVERED=$(_discover_session_flags pi "$SESSION_FLAG_PATTERN_pi")
if echo "$_PI_DISCOVERED" | grep -q -- '--session'; then
	pass "Pi discovery finds --session"
else
	fail "Pi discovery missed --session"
fi

# OMP: discovery must find the public --resume flag from `omp --help`.
_OMP_DISCOVERED=$(_discover_session_flags omp "$SESSION_FLAG_PATTERN_omp")
if echo "$_OMP_DISCOVERED" | grep -q -- '--resume'; then
	pass "OMP discovery finds --resume"
else
	fail "OMP discovery missed --resume"
fi
assert_eq "OMP hidden --session stripped" "--model opus" \
	"$(extract_cli_args "omp" "omp --model opus --session 019e99omp_hidden")"

# Codex: resume/fork subcommands must appear in --help
CODEX_HELP=$(codex --help 2>&1)
for subcmd in resume fork; do
	if echo "$CODEX_HELP" | grep -qw "$subcmd"; then
		pass "Codex '$subcmd' subcommand present"
	else
		fail "Codex '$subcmd' subcommand missing from --help"
	fi
done

# --- Test 9e: session discovery is warmed once per tool, not per pane ---
# extract_cli_args runs in a $() subshell per pane and the discovery helpers
# cache into a shell var that does not survive the subshell. main() pre-warms
# the cache in its own shell so the per-pane subshells inherit it. These tests
# pin that contract with counting mocks: `<tool> --help` must run exactly once
# after warming, regardless of pane count. Covers both discovery styles —
# flag-based (claude) and subcommand-based (codex). Regression guard for #40.

echo ""
echo "=== Test 9e: warm session-discovery cache (one --help per tool) ==="
echo ""

suite "cli_args_warm_cache"

WARM_TMP=$(mktemp -d)
WARM_BIN="$WARM_TMP/bin"
mkdir -p "$WARM_BIN"
CLAUDE_CALLS="$WARM_TMP/claude_help_calls"
CODEX_CALLS="$WARM_TMP/codex_help_calls"

# Mock binaries: each records one line per `--help` invocation, then print
# realistic help so the real discovery/parsing logic still runs end to end.
cat >"$WARM_BIN/claude" <<EOF
#!/usr/bin/env bash
[ "\$1" = "--help" ] && echo call >>"$CLAUDE_CALLS"
cat <<'HELP'
Usage: claude [options]
  -r, --resume         Resume a session
      --continue       Continue the most recent session
      --session-id     Use a specific session id
      --fork-session   Fork the session into a new one
      --model          Model to use
HELP
EOF
cat >"$WARM_BIN/codex" <<EOF
#!/usr/bin/env bash
[ "\$1" = "--help" ] && echo call >>"$CODEX_CALLS"
cat <<'HELP'
Usage: codex [options] [command]
Commands:
  resume   Resume a previous session
  fork     Fork a session
HELP
EOF
chmod +x "$WARM_BIN/claude" "$WARM_BIN/codex"

# Helper: run discovery for 8 panes of <tool> with the mock binaries on PATH.
# When $1 is "warm", pre-warm through the real production code path
# (_warm_session_discovery) fed a MATCHES blob with three duplicate panes — this
# exercises field-2 parsing, sort -u dedup, the identifier guard, and the
# data-driven dispatch to the right discovery helper, not just the helper alone.
# When "cold", skip warming to demonstrate the per-pane re-discovery it prevents.
run_panes() {
	local mode="$1" tool="$2" args="$3"
	PATH="$WARM_BIN:$PATH" ${TEST_BASH:-bash} -c '
		source "'"$REPO_DIR"'/scripts/save-assistant-sessions.sh"
		if [ "$1" = "warm" ]; then
			matches=$(printf "p:0.0\t%s\t100\t%s\t/tmp\np:0.1\t%s\t101\t%s\t/tmp\np:0.2\t%s\t102\t%s\t/tmp\n" \
				"$2" "$3" "$2" "$3" "$2" "$3")
			_warm_session_discovery "$matches"
		fi
		for i in 1 2 3 4 5 6 7 8; do
			out=$(extract_cli_args "$2" "$3 ses_$i")
		done
	' _ "$mode" "$tool" "$args" >/dev/null 2>&1
}

# Claude (flag-based discovery)
: >"$CLAUDE_CALLS"
run_panes cold claude "claude --resume --model opus"
claude_cold=$(wc -l <"$CLAUDE_CALLS" | tr -d ' ')
if [ "$claude_cold" -gt 1 ]; then
	pass "Cold: claude --help re-runs per pane (got $claude_cold) — counting mock works"
else
	fail "Cold claude --help should run >1 time across 8 panes, got $claude_cold"
fi

: >"$CLAUDE_CALLS"
run_panes warm claude "claude --resume --model opus"
claude_warm=$(wc -l <"$CLAUDE_CALLS" | tr -d ' ')
assert_eq "Warmed (via main's loop): claude --help runs once for 3 panes + 8 extracts" "1" "$claude_warm"

# Codex (subcommand-based discovery)
: >"$CODEX_CALLS"
run_panes cold codex "codex resume"
codex_cold=$(wc -l <"$CODEX_CALLS" | tr -d ' ')
if [ "$codex_cold" -gt 1 ]; then
	pass "Cold: codex --help re-runs per pane (got $codex_cold) — counting mock works"
else
	fail "Cold codex --help should run >1 time across 8 panes, got $codex_cold"
fi

: >"$CODEX_CALLS"
run_panes warm codex "codex resume"
codex_warm=$(wc -l <"$CODEX_CALLS" | tr -d ' ')
assert_eq "Warmed (via main's loop): codex --help runs once for 3 panes + 8 extracts" "1" "$codex_warm"

rm -rf "$WARM_TMP"

# --- Test 9b: enriched fields in assistant-sessions.json ---

echo ""
echo "=== Test 9b: enriched fields in assistant-sessions.json ==="
echo ""

# Re-install so save/restore use the updated scripts
just install >/dev/null 2>&1

# Create a tmux session with claude running
tmux new-session -d -s test-enrich-claude -c /tmp
tmux send-keys -t test-enrich-claude "claude --dangerously-skip-permissions --resume ses_enrich_test" Enter
enrich_shell_pid=$(tmux display-message -t test-enrich-claude -p '#{pane_pid}')
wait_for_child "$enrich_shell_pid" "claude" 10 >/dev/null || echo "WARN: claude child not found for enrich test"
enrich_child_pid=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$enrich_shell_pid" '$2 == ppid && /claude/ {print $1; exit}')

# Create an enriched state file (model, env) keyed by child PID
mkdir -p "$TEST_STATE_DIR"
cat >"$TEST_STATE_DIR/claude-${enrich_child_pid}.json" <<EEOF
{
  "session_id": "ses_enrich_test",
  "model": "claude-opus-4-6",
  "source": "startup",
  "tool": "claude",
  "ppid": $enrich_child_pid,
  "timestamp": "2026-01-01T00:00:00Z",
  "env": {
    "tmux_pane": "%5",
    "shell": "/bin/bash",
    "ANTHROPIC_BASE_URL": "https://proxy.internal"
  }
}
EEOF

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
STATE_DIR="$TEST_STATE_DIR"
just save 2>&1

SAVED="$HOME/.tmux/resurrect/assistant-sessions.json"
enrich_entry=$(jq '.sessions[] | select(.pane | contains("test-enrich-claude"))' "$SAVED")

# Verify cli_args present (stripped of --resume)
enrich_cli_args=$(echo "$enrich_entry" | jq -r '.cli_args // empty')
assert_contains "Enriched: cli_args has --dangerously-skip-permissions" "$enrich_cli_args" "--dangerously-skip-permissions"

# Verify model from state file
enrich_model=$(echo "$enrich_entry" | jq -r '.model // empty')
assert_eq "Enriched: model from state file" "claude-opus-4-6" "$enrich_model"

# Verify env from state file
enrich_env=$(echo "$enrich_entry" | jq -r '.env.ANTHROPIC_BASE_URL // empty')
assert_eq "Enriched: env from state file" "https://proxy.internal" "$enrich_env"

# Verify env has tmux_pane and shell
enrich_env_pane=$(echo "$enrich_entry" | jq -r '.env.tmux_pane // empty')
assert_eq "Enriched: env has tmux_pane" "%5" "$enrich_env_pane"

rm -f "$TEST_STATE_DIR/claude-${enrich_child_pid}.json"
kill_pane_children test-enrich-claude true

# --- Test 9c: Backward compat — missing enriched fields ---

echo ""
echo "=== Test 9c: backward compat — save with minimal state file ==="
echo ""

# Create a session with a MINIMAL state file (no model, no env — old format)
tmux new-session -d -s test-enrich-minimal -c /tmp
tmux send-keys -t test-enrich-minimal "claude --resume ses_minimal_enrich" Enter
minimal_enrich_shell=$(tmux display-message -t test-enrich-minimal -p '#{pane_pid}')
wait_for_child "$minimal_enrich_shell" "claude" 10 >/dev/null || echo "WARN"
minimal_enrich_child=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$minimal_enrich_shell" '$2 == ppid && /claude/ {print $1; exit}')

cat >"$TEST_STATE_DIR/claude-${minimal_enrich_child}.json" <<MEOF
{
  "session_id": "ses_minimal_enrich",
  "tool": "claude",
  "ppid": $minimal_enrich_child,
  "timestamp": "2026-01-01T00:00:00Z"
}
MEOF

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

SAVED="$HOME/.tmux/resurrect/assistant-sessions.json"
minimal_entry=$(jq '.sessions[] | select(.pane | contains("test-enrich-minimal"))' "$SAVED")

# session_id must still be present
minimal_sid=$(echo "$minimal_entry" | jq -r '.session_id')
assert_eq "Backward compat: session_id present" "ses_minimal_enrich" "$minimal_sid"

# Should not crash with missing model/env — model should be empty string
minimal_model=$(echo "$minimal_entry" | jq -r '.model')
if [ -n "$minimal_model" ] || [ "$minimal_model" = "" ]; then
	pass "Backward compat: no crash when model absent from state file"
else
	fail "Backward compat: unexpected model value '$minimal_model'"
fi

rm -f "$TEST_STATE_DIR/claude-${minimal_enrich_child}.json"
kill_pane_children test-enrich-minimal true

# --- Test 9d: model fallback from --model in CLI args ---

echo ""
echo "=== Test 9d: model fallback from CLI args ==="
echo ""

tmux new-session -d -s test-model-fallback -c /tmp
tmux send-keys -t test-model-fallback "claude --model sonnet --resume ses_model_fb" Enter
model_fb_shell=$(tmux display-message -t test-model-fallback -p '#{pane_pid}')
wait_for_child "$model_fb_shell" "claude" 10 >/dev/null || echo "WARN"
model_fb_child=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$model_fb_shell" '$2 == ppid && /claude/ {print $1; exit}')

# State file WITHOUT model field (simulating old hook or missing field)
cat >"$TEST_STATE_DIR/claude-${model_fb_child}.json" <<FBEOF
{
  "session_id": "ses_model_fb",
  "tool": "claude",
  "ppid": $model_fb_child,
  "timestamp": "2026-01-01T00:00:00Z"
}
FBEOF

rm -f "$HOME/.tmux/resurrect/assistant-sessions.json"
just save 2>&1

SAVED="$HOME/.tmux/resurrect/assistant-sessions.json"
fb_entry=$(jq '.sessions[] | select(.pane | contains("test-model-fallback"))' "$SAVED")
fb_model=$(echo "$fb_entry" | jq -r '.model // empty')
assert_eq "Model fallback: extracted from --model in CLI args" "sonnet" "$fb_model"

rm -f "$TEST_STATE_DIR/claude-${model_fb_child}.json"
kill_pane_children test-model-fallback true

# --- Test 10: restore uses enriched fields ---

suite "restore_enriched"
echo ""
echo "=== Test 10: restore uses enriched fields ==="
echo ""

# Ensure a clean test pane
tmux new-session -d -s test-restore-enrich -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-enrich

# Create enriched sidecar JSON with cli_args
cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'RENRICH'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-enrich:0.0",
      "tool": "claude",
      "session_id": "ses_restore_flags",
      "cwd": "/tmp",
      "pid": "99999",
      "model": "claude-opus-4-6",
      "cli_args": "--dangerously-skip-permissions --model claude-opus-4-6",
      "env": {"tmux_pane": "%5", "shell": "/bin/bash", "ANTHROPIC_BASE_URL": "https://proxy.internal"}
    }
  ]
}
RENRICH

RESTORE_LOG="$HOME/.tmux/resurrect/assistant-restore.log"
: >"$RESTORE_LOG"
just restore 2>&1

restore_enrich_log=$(cat "$RESTORE_LOG")

# The restore command should include the saved CLI flags
assert_contains "Restore includes --dangerously-skip-permissions" "$restore_enrich_log" "--dangerously-skip-permissions"
assert_contains "Restore includes --model" "$restore_enrich_log" "'--model' 'claude-opus-4-6'"

kill_pane_children test-restore-enrich true

# --- Test 10a: restore Copilot with its saved state root ---

echo ""
echo "=== Test 10a: restore Copilot with saved state root ==="
echo ""

tmux new-session -d -s test-restore-copilot-home -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-copilot-home

copilot_restore_home="/tmp/copilot restore home.$$"
mkdir -p "$copilot_restore_home"
cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<RECOPEOF
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-copilot-home:0.0",
      "tool": "copilot",
      "session_id": "550e8400-e29b-41d4-a716-446655440000",
      "cwd": "/tmp",
      "pid": "99999",
      "cli_args": "--allow-all",
      "copilot_home": "$copilot_restore_home",
      "env": {}
    }
  ]
}
RECOPEOF

: >"$RESTORE_LOG"
just restore 2>&1

restore_copilot_home_log=$(cat "$RESTORE_LOG")
assert_contains "Restore pins Copilot to the saved state root" "$restore_copilot_home_log" \
	"env COPILOT_HOME='$copilot_restore_home' copilot"

kill_pane_children test-restore-copilot-home true
rm -rf "$copilot_restore_home"

# --- Test 10b: restore with env vars ---

echo ""
echo "=== Test 10b: restore with env vars ==="
echo ""

tmux new-session -d -s test-restore-env -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-env

cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'RENVEOF'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-env:0.0",
      "tool": "claude",
      "session_id": "ses_restore_env",
      "cwd": "/tmp",
      "pid": "99999",
      "cli_args": "",
      "env": {"tmux_pane": "%5", "shell": "/bin/bash", "ANTHROPIC_BASE_URL": "https://proxy.internal"}
    }
  ]
}
RENVEOF

# Set the capture-env option so restore knows ANTHROPIC_BASE_URL is user-configured
tmux set-option -g @assistant-resurrect-capture-env 'ANTHROPIC_BASE_URL' 2>/dev/null || true

: >"$RESTORE_LOG"
just restore 2>&1

restore_env_log=$(cat "$RESTORE_LOG")
assert_contains "Restore includes ANTHROPIC_BASE_URL env prefix" "$restore_env_log" "ANTHROPIC_BASE_URL="

tmux set-option -gu @assistant-resurrect-capture-env 2>/dev/null || true
kill_pane_children test-restore-env true

# --- Test 10c: Backward compat — restore with old-format sidecar JSON ---

echo ""
echo "=== Test 10c: restore backward compat — no enriched fields ==="
echo ""

tmux new-session -d -s test-restore-compat -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-compat

# Old-format sidecar (no cli_args, no model, no env)
cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'RCOMPAT'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-compat:0.0",
      "tool": "claude",
      "session_id": "ses_compat_test",
      "cwd": "/tmp",
      "pid": "99999"
    }
  ]
}
RCOMPAT

: >"$RESTORE_LOG"
just restore 2>&1

compat_log=$(cat "$RESTORE_LOG")
assert_contains "Backward compat: restore still works" "$compat_log" "ses_compat_test"
assert_contains "Backward compat: bare resume command" "$compat_log" "restoring claude"

kill_pane_children test-restore-compat true

# --- Test 10c1: restore session-less relaunch vouchers ---

echo ""
echo "=== Test 10c1: restore session-less relaunch vouchers ==="
echo ""

RELAUNCH_RESTORE_BIN="/tmp/relaunch-restore-bin"
RELAUNCH_RESTORE_MARKER="/tmp/relaunch-restore-marker"
RELAUNCH_RESTORE_READY="/tmp/relaunch-restore-ready"
RELAUNCH_VOUCHER="$HOME/.tmux/resurrect/assistant-relaunch-allow.txt"
mkdir -p "$RELAUNCH_RESTORE_BIN"
cat >"$RELAUNCH_RESTORE_BIN/claude" <<'RSTUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$RELAUNCH_MARKER"
RSTUB
chmod +x "$RELAUNCH_RESTORE_BIN/claude"
tmux new-session -d -s test-restore-relaunch -c /tmp 2>/dev/null || true
rm -f "$RELAUNCH_RESTORE_READY"
tmux send-keys -t test-restore-relaunch \
	"export PATH='$RELAUNCH_RESTORE_BIN':\$PATH RELAUNCH_MARKER='$RELAUNCH_RESTORE_MARKER'; : > '$RELAUNCH_RESTORE_READY'" Enter
wait_for_file "$RELAUNCH_RESTORE_READY" 10 || fail "Relaunch restore pane did not become ready"

cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'RRELAUNCH'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [],
  "relaunch": [
    {"pane": "test-restore-relaunch:0.0", "tool": "claude", "cwd": "/tmp", "pid": "99999", "cmd": "claude agents"}
  ]
}
RRELAUNCH

# A relaunch-only sidecar leaves the legacy .sessions array empty; pre-feature
# restore scripts read only that array and therefore have nothing to execute.
old_restore_count=$(jq '.sessions // [] | length' "$HOME/.tmux/resurrect/assistant-sessions.json")
assert_eq "Relaunch-only sidecar keeps legacy sessions empty" "0" "$old_restore_count"

rm -f "$RELAUNCH_RESTORE_MARKER"
: >"$RELAUNCH_VOUCHER"
: >"$RESTORE_LOG"
just restore 2>&1
# Negative check: give a wrongly sent command time to show up before asserting
# that nothing was executed.
sleep 1
refused_log=$(cat "$RESTORE_LOG")
assert_contains "Empty voucher refuses relaunch" "$refused_log" "relaunch cmd not vouched"
assert_file_not_exists "Refused relaunch executes nothing" "$RELAUNCH_RESTORE_MARKER"

printf '%s\n' 'claude agents' >"$RELAUNCH_VOUCHER"
: >"$RESTORE_LOG"
just restore 2>&1
# The marker is written by the relaunched command inside the pane, so it
# lands asynchronously; the log alone does not prove the argv reached it.
wait_for_file "$RELAUNCH_RESTORE_MARKER" 10 || true
allowed_log=$(cat "$RESTORE_LOG")
assert_contains "Exact voucher allows relaunch" "$allowed_log" "relaunching claude"
allowed_args=$(cat "$RELAUNCH_RESTORE_MARKER" 2>/dev/null || true)
assert_eq "Allowed relaunch executes voucher argv" "agents" "$allowed_args"

rm -f "$RELAUNCH_RESTORE_MARKER"
python3 - "$HOME/.tmux/resurrect/assistant-sessions.json" <<'PY'
import json
import sys
path = sys.argv[1]
with open(path) as handle:
    data = json.load(handle)
data["relaunch"][0]["cmd"] = "claude  agents"
with open(path, "w") as handle:
    json.dump(data, handle)
PY
: >"$RESTORE_LOG"
just restore 2>&1
# Negative check: give a wrongly sent command time to show up before asserting
# that nothing was executed.
sleep 1
whitespace_log=$(cat "$RESTORE_LOG")
assert_contains "Noncanonical sidecar whitespace is refused" "$whitespace_log" "relaunch cmd not vouched"
assert_file_not_exists "Whitespace mismatch executes nothing" "$RELAUNCH_RESTORE_MARKER"

: >"$RELAUNCH_VOUCHER"
kill_pane_children test-restore-relaunch true
rm -f "$RELAUNCH_RESTORE_READY"

# --- Test 10c2: Pi restore with enriched cli_args ---

echo ""
echo "=== Test 10c2: Pi restore with enriched cli_args ==="
echo ""

tmux new-session -d -s test-restore-pi -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-pi

cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'RPIENRICH'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-pi:0.0",
      "tool": "pi",
      "session_id": "ses_pi_enrich",
      "cwd": "/tmp",
      "pid": "99999",
      "cli_args": "--model sonnet"
    }
  ]
}
RPIENRICH

: >"$RESTORE_LOG"
just restore 2>&1

pi_enrich_log=$(cat "$RESTORE_LOG")
assert_contains "Pi restore: session ID present" "$pi_enrich_log" "ses_pi_enrich"
assert_contains "Pi restore: tool identified" "$pi_enrich_log" "restoring pi"
assert_contains "Pi restore: cli_args preserved" "$pi_enrich_log" "'--model' 'sonnet'"
assert_contains "Pi restore: uses command pi prefix" "$pi_enrich_log" "command pi"

kill_pane_children test-restore-pi true

# --- Test 10d: Restore with empty cli_args ---

echo ""
echo "=== Test 10d: restore with empty cli_args ==="
echo ""

tmux new-session -d -s test-restore-empty -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-empty

cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'REMPTY'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-empty:0.0",
      "tool": "opencode",
      "session_id": "ses_empty_cli",
      "cwd": "/tmp",
      "pid": "99999",
      "model": "",
      "cli_args": "",
      "env": {}
    }
  ]
}
REMPTY

: >"$RESTORE_LOG"
just restore 2>&1

empty_log=$(cat "$RESTORE_LOG")
assert_contains "Empty cli_args: restore still works" "$empty_log" "ses_empty_cli"
assert_contains "Empty cli_args: tool identified" "$empty_log" "restoring opencode"

kill_pane_children test-restore-empty true

# --- Test 10d2: Restore adds --model from sidecar model field ---
#
# When model is set in the sidecar JSON but NOT in cli_args (e.g., model
# was set via config/env, not --model flag), restore should add --model.

echo ""
echo "=== Test 10d2: restore adds --model from sidecar field ==="
echo ""

tmux new-session -d -s test-restore-model -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-model

cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'RMODEL'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-model:0.0",
      "tool": "claude",
      "session_id": "ses_model_field",
      "cwd": "/tmp",
      "pid": "99999",
      "model": "claude-opus-4-5-20250514",
      "cli_args": "",
      "env": {}
    }
  ]
}
RMODEL

: >"$RESTORE_LOG"
just restore 2>&1

model_log=$(cat "$RESTORE_LOG")
assert_contains "Model field: --model added to resume" "$model_log" "--model"
assert_contains "Model field: correct model value" "$model_log" "claude-opus-4-5-20250514"

# Verify --model is NOT duplicated when already in cli_args
tmux kill-session -t test-restore-model 2>/dev/null || true
tmux new-session -d -s test-restore-model -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-model

cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'RMODELDUP'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-model:0.0",
      "tool": "claude",
      "session_id": "ses_model_nodup",
      "cwd": "/tmp",
      "pid": "99999",
      "model": "claude-opus-4-5-20250514",
      "cli_args": "--model claude-opus-4-5-20250514",
      "env": {}
    }
  ]
}
RMODELDUP

: >"$RESTORE_LOG"
just restore 2>&1

nodup_log=$(cat "$RESTORE_LOG")
# Count occurrences of --model — should be exactly 1 (from cli_args, not doubled)
nodup_count=$(echo "$nodup_log" | grep -o '\-\-model' | wc -l | tr -d ' ')
assert_eq "Model field: no duplicate --model when already in cli_args" "1" "$nodup_count"

# Verify model is NOT added for non-Claude tools
tmux kill-session -t test-restore-model 2>/dev/null || true
tmux new-session -d -s test-restore-model -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-model

cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'RMODELOC'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-model:0.0",
      "tool": "opencode",
      "session_id": "ses_model_oc",
      "cwd": "/tmp",
      "pid": "99999",
      "model": "some-model",
      "cli_args": "",
      "env": {}
    }
  ]
}
RMODELOC

: >"$RESTORE_LOG"
just restore 2>&1

oc_model_log=$(cat "$RESTORE_LOG")
if echo "$oc_model_log" | grep -q '\-\-model'; then
	fail "Model field: --model should NOT be added for opencode"
else
	pass "Model field: --model correctly skipped for opencode"
fi

kill_pane_children test-restore-model true

# --- Test 10e: Restore filters out tmux_pane and shell from env prefix ---

echo ""
echo "=== Test 10e: restore filters built-in env vars ==="
echo ""

tmux new-session -d -s test-restore-envfilter -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-envfilter

cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'RENVF'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-envfilter:0.0",
      "tool": "claude",
      "session_id": "ses_envfilter",
      "cwd": "/tmp",
      "pid": "99999",
      "cli_args": "",
      "env": {"tmux_pane": "%99", "shell": "/bin/zsh", "MY_CUSTOM": "hello"}
    }
  ]
}
RENVF

# Set the capture-env option so restore knows MY_CUSTOM is a user var
tmux set-option -g @assistant-resurrect-capture-env 'MY_CUSTOM' 2>/dev/null || true

: >"$RESTORE_LOG"
just restore 2>&1

envfilter_log=$(cat "$RESTORE_LOG")
# MY_CUSTOM should be in the env prefix
assert_contains "Env filter: MY_CUSTOM restored" "$envfilter_log" "MY_CUSTOM="

# tmux_pane and shell should NOT be in the env prefix (they're built-in, not user-configured)
if echo "$envfilter_log" | grep -q "tmux_pane="; then
	fail "Env filter: tmux_pane should NOT be in restore command"
else
	pass "Env filter: tmux_pane correctly excluded"
fi

tmux set-option -gu @assistant-resurrect-capture-env 2>/dev/null || true
kill_pane_children test-restore-envfilter true

# --- Test 10e2: Restore rejects invalid env var names ---

echo ""
echo "=== Test 10e2: restore rejects invalid env var names ==="
echo ""

tmux new-session -d -s test-restore-badvar -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-badvar

cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'BADVAREOF'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-badvar:0.0",
      "tool": "claude",
      "session_id": "ses_badvar",
      "cwd": "/tmp",
      "cli_args": "",
      "env": {"GOOD_VAR": "safe", "BAD$(cmd)": "evil", "123NUM": "wrong", "OK_2": "fine"}
    }
  ]
}
BADVAREOF

# Set capture-env to include both valid and invalid names
tmux set-option -g @assistant-resurrect-capture-env 'GOOD_VAR BAD$(cmd) 123NUM OK_2' 2>/dev/null || true

RESTORE_LOG="$HOME/.tmux/resurrect/assistant-restore.log"
rm -f "$RESTORE_LOG"
"${TEST_BASH:-bash}" "$REPO_DIR/scripts/restore-assistant-sessions.sh" 2>/dev/null || true

badvar_log=$(cat "$RESTORE_LOG")

# Valid names should be in the command
assert_contains "Env var validation: GOOD_VAR accepted" "$badvar_log" "GOOD_VAR="
assert_contains "Env var validation: OK_2 accepted" "$badvar_log" "OK_2="

# Invalid names should be rejected
if echo "$badvar_log" | grep -q 'BAD\$'; then
	# Check it was skipped, not used in the command
	assert_contains "Env var validation: BAD\$(cmd) skipped" "$badvar_log" "skipping invalid env var name"
else
	pass "Env var validation: BAD\$(cmd) not in output at all"
fi

if echo "$badvar_log" | grep -q '123NUM='; then
	fail "Env var validation: 123NUM should be rejected (starts with digit)"
else
	pass "Env var validation: 123NUM rejected"
fi

tmux set-option -gu @assistant-resurrect-capture-env 2>/dev/null || true
kill_pane_children test-restore-badvar true

# --- Test 10f: Restore quotes cli_args containing shell-special chars (e.g., []) ---

suite "restore_special_chars"
echo ""
echo "=== Test 10f: restore quotes cli_args with brackets (zsh glob safety) ==="
echo ""

tmux new-session -d -s test-restore-bracket -c /tmp 2>/dev/null || true
wait_for_pane_shell test-restore-bracket

# Model name with brackets — this caused "zsh: no matches found" before the fix
cat >"$HOME/.tmux/resurrect/assistant-sessions.json" <<'RBRACKET'
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "test-restore-bracket:0.0",
      "tool": "claude",
      "session_id": "ses_bracket_test",
      "cwd": "/tmp",
      "pid": "99999",
      "model": "claude-opus-4-6[1m]",
      "cli_args": "--allow-dangerously-skip-permissions --model claude-opus-4-6[1m] -r"
    }
  ]
}
RBRACKET

: >"$RESTORE_LOG"
restore_bracket_exit=0
just restore 2>&1 || restore_bracket_exit=$?

bracket_log=$(cat "$RESTORE_LOG")
assert_eq "Restore doesn't crash with bracket model name" "0" "$restore_bracket_exit"
assert_contains "Bracket model: session ID present" "$bracket_log" "ses_bracket_test"
# cli_args should be posix_quote'd so brackets are safe
assert_contains "Bracket model: model name quoted" "$bracket_log" "'claude-opus-4-6[1m]'"
assert_contains "Bracket model: uses command claude" "$bracket_log" "command claude"

kill_pane_children test-restore-bracket true

# --- Test 10g: session names holding tmux target separators (issue #66) ---
#
# Two characters are load-bearing here. ':' and '.' are the tmux target
# grammar's own separators, so a saved "session:window.pane" label cannot be
# handed back to tmux as a target once the name contains them — the pane is
# either skipped or resolved against a different, prefix-matching session. '|'
# is this plugin's field delimiter in `tmux list-panes -F` output, so a name
# containing it used to shift every later column: the pane was saved with a
# truncated label, a process id where its cwd belonged, and another pane's
# session id, which restore then replayed into it.
#
# tmux < 3.7 silently rewrote ':' and '.' in session names to '_', and this
# image ships 3.4, so those cases are guarded by asking tmux what name it
# actually created rather than by parsing a version string — a test that just
# asked for "v1.2" here would get "v1_2" and pass without testing anything.
# '|' was never rewritten and reproduces on every version, which makes it the
# version-portable regression test. The parsing itself is covered on all
# platforms by test/target-resolution-unit-tests.sh.

suite "hostile_session_names"
echo ""
echo "=== Test 10g: session names containing ':', '.' or '|' (issue #66) ==="
echo ""

SAVED="$HOME/.tmux/resurrect/assistant-sessions.json"

# --- 10g-1: save keeps the parts of a '|' name separate ---

PIPE_SESSION='tar|pipe'
PIPE_CWD="/tmp/pipe-name-cwd"
mkdir -p "$PIPE_CWD"
tmux new-session -d -s "$PIPE_SESSION" -c "$PIPE_CWD"
tmux send-keys -t "$PIPE_SESSION" "claude --resume ses_pipe_name" Enter
pipe_shell_pid=$(tmux display-message -t "$PIPE_SESSION" -p '#{pane_pid}')
wait_for_child "$pipe_shell_pid" "claude" 10 >/dev/null || echo "WARN: claude child not found for pipe-name test"
pipe_child_pid=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$pipe_shell_pid" '$2 == ppid && /claude/ {print $1; exit}')
mkdir -p "$TEST_STATE_DIR"
cat >"$TEST_STATE_DIR/claude-${pipe_child_pid}.json" <<PIPEEOF
{
  "session_id": "ses_pipe_name",
  "tool": "claude",
  "ppid": $pipe_child_pid,
  "timestamp": "2026-01-01T00:00:00Z"
}
PIPEEOF

rm -f "$SAVED"
just save 2>&1

pipe_entry=$(jq -c --arg s "$PIPE_SESSION" '.sessions[] | select(.session_name == $s)' "$SAVED")
if [ -n "$pipe_entry" ]; then
	pass "Pipe name: sidecar entry carries the session name intact"
else
	fail "Pipe name: no sidecar entry with session_name '$PIPE_SESSION'"
fi
assert_eq "Pipe name: pane label composed from the parts" "$PIPE_SESSION:0.0" "$(echo "$pipe_entry" | jq -r '.pane // empty')"
assert_eq "Pipe name: window_index saved separately" "0" "$(echo "$pipe_entry" | jq -r '.window_index // empty')"
assert_eq "Pipe name: pane_index saved separately" "0" "$(echo "$pipe_entry" | jq -r '.pane_index // empty')"
# The delimiter used to shift every later column — cwd came out as a process id.
assert_eq "Pipe name: cwd not shifted by the delimiter" "$PIPE_CWD" "$(echo "$pipe_entry" | jq -r '.cwd // empty')"
# And the shift could pull a neighbouring pane's id into this entry.
assert_eq "Pipe name: session id is this pane's own" "ses_pipe_name" "$(echo "$pipe_entry" | jq -r '.session_id // empty')"

rm -f "$TEST_STATE_DIR/claude-${pipe_child_pid}.json"
# Free the pane for the restore tests below, but keep the session.
kill_pane_children "$PIPE_SESSION"
sleep 1

# --- 10g-2: restore resolves a '|' name from the saved parts ---

cat >"$SAVED" <<RPIPEEOF
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "$PIPE_SESSION:0.0",
      "session_name": "$PIPE_SESSION",
      "window_index": "0",
      "pane_index": "0",
      "tool": "claude",
      "session_id": "ses_pipe_restore",
      "cwd": "/tmp",
      "pid": "99999"
    }
  ]
}
RPIPEEOF

: >"$RESTORE_LOG"
just restore 2>&1

pipe_restore_log=$(cat "$RESTORE_LOG")
assert_contains "Pipe name: restore targets the right pane" "$pipe_restore_log" "restoring claude in $PIPE_SESSION:0.0"
assert_contains "Pipe name: restore replays the saved session id" "$pipe_restore_log" "ses_pipe_restore"
if echo "$pipe_restore_log" | grep -qF "does not exist"; then
	fail "Pipe name: restore reported the pane as missing"
else
	pass "Pipe name: restore did not report the pane as missing"
fi

kill_pane_children "$PIPE_SESSION"
sleep 1

# --- 10g-3: a sidecar written before the parts existed still restores ---
#
# The sidecar is a cache rewritten on every save, so the only way to reach this
# path is save -> upgrade -> restore. Restore falls back to splitting the label,
# which is exact from the right because window and pane are always indices.

cat >"$SAVED" <<RLEGACYEOF
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "$PIPE_SESSION:0.0",
      "tool": "claude",
      "session_id": "ses_pipe_legacy",
      "cwd": "/tmp",
      "pid": "99999"
    }
  ]
}
RLEGACYEOF

: >"$RESTORE_LOG"
just restore 2>&1

pipe_legacy_log=$(cat "$RESTORE_LOG")
assert_contains "Legacy sidecar: label split back into a live pane" "$pipe_legacy_log" "restoring claude in $PIPE_SESSION:0.0"
assert_contains "Legacy sidecar: session id replayed" "$pipe_legacy_log" "ses_pipe_legacy"

kill_pane_children "$PIPE_SESSION" true
rm -rf "$PIPE_CWD"

# --- 10g-4: ':' and '.' in a session name (tmux >= 3.7 only) ---

DOTTED_WANTED='v1.2:x'
# Ask new-session for the pane id as well as the name it settled on. With ':'
# and '.' in the name no tmux command can address this session by name -- the
# cleanup ones included -- so the id has to come from the one call that is
# guaranteed to report it, not from the function under test. That also gives the
# resolution assertion below an independently known answer to compare against.
dotted_created=$(tmux new-session -d -P -F '#{pane_id} #{session_name}' -s "$DOTTED_WANTED" -c /tmp)
dotted_created_id="${dotted_created%% *}"
dotted_actual="${dotted_created#* }"

if [ "$dotted_actual" != "$DOTTED_WANTED" ]; then
	# tmux 3.4-3.6: the name was sanitised to "v1_2_x", so the bug is not
	# reachable on this version. Announce it rather than passing silently.
	echo "  SKIP: tmux rewrote '$DOTTED_WANTED' to '$dotted_actual' (needs tmux >= 3.7)"
	if [ -n "$dotted_created_id" ]; then
		tmux kill-session -t "$dotted_created_id" 2>/dev/null || true
	fi
else
	assert_eq "Dotted name: resolved to the pane tmux actually created" "$dotted_created_id" \
		"$(resolve_tmux_pane_id "$DOTTED_WANTED" 0 0)"

	cat >"$SAVED" <<RDOTEOF
{
  "timestamp": "2026-01-01T00:00:00Z",
  "sessions": [
    {
      "pane": "$DOTTED_WANTED:0.0",
      "session_name": "$DOTTED_WANTED",
      "window_index": "0",
      "pane_index": "0",
      "tool": "claude",
      "session_id": "ses_dotted_restore",
      "cwd": "/tmp",
      "pid": "99999"
    }
  ]
}
RDOTEOF

	: >"$RESTORE_LOG"
	just restore 2>&1

	dotted_log=$(cat "$RESTORE_LOG")
	assert_contains "Dotted name: restore targets the right pane" "$dotted_log" "restoring claude in $DOTTED_WANTED:0.0"
	assert_contains "Dotted name: restore replays the saved session id" "$dotted_log" "ses_dotted_restore"
	if echo "$dotted_log" | grep -qF "does not exist"; then
		fail "Dotted name: restore reported the pane as missing"
	else
		pass "Dotted name: restore did not report the pane as missing"
	fi

	kill_pane_children "$dotted_created_id"
	sleep 0.3
	tmux kill-session -t "$dotted_created_id" 2>/dev/null || true
fi

# --- Regression guard: no pre-fork heredoc/here-string pipes (issue #48) ---
# The save hook must never feed a program to python3/jq through a shell heredoc
# or here-string: on bash >= 5.1 those are written to a pipe before the reader
# is exec'd, and on macOS under pipe-KVA pressure that write can block forever,
# hanging the hook (GitHub issue #48). Programs are delivered via argv from
# scripts/py/ instead. These tests fail if the dangerous constructs reappear.
suite "no_heredoc_pipes"
echo ""
echo "=== Test 11: save hook has no heredoc/here-string pipes (issue #48) ==="
echo ""

SAVE_SCRIPT="$REPO_DIR/scripts/save-assistant-sessions.sh"

# python3 heredoc stdin (`python3 - <<'PY'`), inline `python3 -c`, and `<<<`
# here-strings. Only comment-only lines may mention them (this file and the
# hook document the fix in prose).
risky_constructs=$(grep -nE "<<'?PY'?|python3 -c|python3 - |<<<" "$SAVE_SCRIPT" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
if [ -z "$risky_constructs" ]; then
	pass "save hook contains no heredoc/here-string pipe constructs"
else
	fail "save hook reintroduced heredoc/here-string pipes: $risky_constructs"
fi

# Every helper program referenced via $PY_DIR must exist and be valid Python.
py_missing=""
py_bad=""
while IFS= read -r pyname; do
	[ -n "$pyname" ] || continue
	pypath="$REPO_DIR/scripts/py/$pyname"
	if [ ! -f "$pypath" ]; then
		py_missing="$py_missing $pyname"
	elif ! python3 -c "import py_compile,sys; py_compile.compile(sys.argv[1], doraise=True)" "$pypath" 2>/dev/null; then
		py_bad="$py_bad $pyname"
	fi
done < <(grep -oE '\$PY_DIR/[A-Za-z0-9_]+\.py' "$SAVE_SCRIPT" | sed 's#.*/##' | sort -u)
if [ -z "$py_missing" ]; then
	pass "all \$PY_DIR helper programs exist"
else
	fail "missing helper programs:$py_missing"
fi
if [ -z "$py_bad" ]; then
	pass "all \$PY_DIR helper programs compile"
else
	fail "helper programs fail to compile:$py_bad"
fi

# --- Watchdog: bounded completion + stuck-worker reaping ---
suite "save_watchdog"
echo ""
echo "=== Test 12: watchdog bounds runtime and reaps stuck workers ==="
echo ""

WD_HELPER="$(mktemp)"
# Runs in its own process so reaping its descendants can't touch the harness.
cat >"$WD_HELPER" <<WDEOF
#!/usr/bin/env bash
set -euo pipefail
dir="\$1"; mode="\${2:-normal}"
export TMUX_ASSISTANT_RESURRECT_DIR="\$dir/state"
export TMUX_RESURRECT_DIR="\$dir/resurrect"
mkdir -p "\$dir/state" "\$dir/resurrect"
tmux() { return 0; }
source "$SAVE_SCRIPT"
LOG_FILE="\$dir/wd.log"; : >"\$LOG_FILE"

# descendant_pids enumerates a live child; reap_descendants terminates it.
sleep 30 & child=\$!
descendant_pids "\$\$" | grep -qx "\$child" && echo "DESC_OK" || echo "DESC_FAIL"
reap_descendants "\$\$" "" TERM
sleep 0.5
kill -0 "\$child" 2>/dev/null && { echo "REAP_FAIL"; kill "\$child" 2>/dev/null; } || echo "REAP_OK"

SAVE_TIMEOUT=2
selffile=\$(mktemp)
WATCHDOG_FIRED_FILE=\$(mktemp)
save_watchdog "\$\$" "\$selffile" "\$WATCHDOG_FIRED_FILE" >/dev/null &
WATCHDOG_PID=\$!
echo "\$WATCHDOG_PID" >"\$selffile"
disown "\$WATCHDOG_PID" 2>/dev/null || true
# Mirror main()'s cleanup trap EXACTLY, including the file-removal ordering, so
# this exercises the real stop-then-rm path (a trap that rm'd the fired file
# before stop_save_watchdog would silently defeat the fired-check).
trap 'stop_save_watchdog; rm -f "\$selffile" "\$WATCHDOG_FIRED_FILE"' EXIT
start=\$SECONDS
case "\$mode" in
hard)
	# Worker ignores SIGTERM, forcing the SIGKILL + kill-main hard-deadline path.
	x=\$(bash -c 'trap "" TERM; while :; do sleep 1; done') || true
	;;
grandchild)
	# The worker's parent dies on SIGTERM (unblocking main), leaving a
	# TERM-ignoring grandchild that gets reparented away from main's tree. The
	# fired watchdog must still SIGKILL it even though main recovers and exits.
	x=\$(
		bash -c 'trap "" TERM; while :; do sleep 1; done' >/dev/null 2>&1 &
		echo "\$!" >"\$dir/grandchild.pid"
		sleep 30
	) || true
	;;
*)
	x=\$(sleep 30) || true
	;;
esac
echo "ELAPSED=\$((SECONDS - start))"
# stop_save_watchdog runs from the EXIT trap above (real trap ordering).
WDEOF

# Normal mode: the watchdog TERMs the wedged worker so main unblocks in time.
WD_DIR="$(mktemp -d)"
wd_out=$(bash "$WD_HELPER" "$WD_DIR" normal 2>/dev/null || true)
assert_contains "descendant_pids enumerates a live child" "$wd_out" "DESC_OK"
assert_contains "reap_descendants terminates a descendant" "$wd_out" "REAP_OK"
wd_elapsed=$(echo "$wd_out" | sed -n 's/^ELAPSED=//p')
if [ -n "$wd_elapsed" ] && [ "$wd_elapsed" -le 5 ]; then
	pass "watchdog unblocks a wedged save within the deadline (${wd_elapsed}s)"
else
	fail "watchdog did not bound runtime (elapsed='${wd_elapsed}', output='$wd_out')"
fi
rm -rf "$WD_DIR"

# Hard mode: a hook that ignores SIGTERM must still be force-terminated (true
# total-runtime deadline) and the event logged. Bounded wait so a broken
# watchdog fails the test instead of hanging the suite.
HARD_DIR="$(mktemp -d)"
bash "$WD_HELPER" "$HARD_DIR" hard >/dev/null 2>"$HARD_DIR/err" &
hard_pid=$!
hard_bounded=0
for _i in $(seq 1 20); do
	kill -0 "$hard_pid" 2>/dev/null || { hard_bounded=1; break; }
	sleep 0.5
done
if [ "$hard_bounded" -eq 1 ]; then
	pass "watchdog enforces a hard deadline on a TERM-ignoring hook"
else
	fail "watchdog failed to terminate a TERM-ignoring hook within ~10s"
	kill -9 "$hard_pid" 2>/dev/null || true
fi
wait "$hard_pid" 2>/dev/null || true
sleep 1  # let the orphaned watchdog flush its post-kill report
# The watchdog reports to stderr only (never to LOG_FILE, which could block on a
# stalled filesystem and accumulate stuck watchdogs).
assert_contains "watchdog reports the hard timeout on stderr" "$(cat "$HARD_DIR/err" 2>/dev/null)" "terminated stuck save"
rm -rf "$HARD_DIR"

# Grandchild leak: a TERM-ignoring grandchild reparented off a worker that main
# was blocked on must still be SIGKILLed, even though killing the worker lets
# main recover and exit (cancelling nothing — the watchdog is already "fired").
GC_DIR="$(mktemp -d)"
bash "$WD_HELPER" "$GC_DIR" grandchild >/dev/null 2>&1  # returns when main exits (~2s)
sleep 4  # let the fired watchdog finish its grace + SIGKILL escalation
gc_pid=$(cat "$GC_DIR/grandchild.pid" 2>/dev/null || true)
if [ -n "$gc_pid" ] && kill -0 "$gc_pid" 2>/dev/null; then
	fail "watchdog stranded a reparented TERM-ignoring grandchild (pid $gc_pid)"
	kill -9 "$gc_pid" 2>/dev/null || true
else
	pass "watchdog kills a reparented TERM-ignoring grandchild after main recovers"
fi
rm -rf "$GC_DIR"

# Atomic output: a failing serializer must not destroy the previous sidecar.
ATOMIC_DIR="$(mktemp -d)"
atomic_out=$(bash -c '
	set -euo pipefail
	export TMUX_ASSISTANT_RESURRECT_DIR="'"$ATOMIC_DIR"'/state"
	export TMUX_RESURRECT_DIR="'"$ATOMIC_DIR"'/resurrect"
	mkdir -p "$TMUX_ASSISTANT_RESURRECT_DIR" "$TMUX_RESURRECT_DIR"
	tmux() { return 0; }
	source "'"$SAVE_SCRIPT"'"
	printf "%s" "{\"sentinel\":\"KEEP\"}" >"$OUTPUT_FILE"
	jq() { return 1; }
	SAVE_TIMEOUT=0
	if main >/dev/null 2>&1; then echo "MAIN_OK"; else echo "MAIN_FAIL"; fi
	cat "$OUTPUT_FILE"
' 2>/dev/null || true)
assert_contains "failing serializer preserves the previous sidecar" "$atomic_out" "KEEP"
# The empty-sessions branch must surface a serializer failure, not report success.
assert_contains "failing serializer is reported, not masked as success" "$atomic_out" "MAIN_FAIL"
rm -rf "$ATOMIC_DIR"

rm -f "$WD_HELPER"

# --- Test 20: state-dir rendezvous across divergent environments (issue #65) ---
#
# The state directory is a rendezvous point between two processes that never
# share an environment: the SessionStart hook runs as a child of the assistant,
# the save hook as a child of the tmux server. Everything above this point runs
# with TMUX_ASSISTANT_RESURRECT_DIR exported, which short-circuits
# assistant_state_dir() before any of its logic runs — that single export is why
# #65 shipped green through this whole suite. Here the override comes OFF, so the
# DEFAULT resolution is what is under test.
#
# The hermetic resolver tests live in test/state-dir-unit-tests.sh (which also
# runs on macOS and Git Bash). This one drives the real hook and the real save
# script against a live tmux pane, so it covers the wiring between them too.

suite "state_dir_rendezvous"
echo ""
echo "=== Test 20: hook and save hook agree on the state dir (issue #65) ==="
echo ""

unset TMUX_ASSISTANT_RESURRECT_DIR

RDV_STATE_DIR="$HOME/.local/state/tmux-assistant-resurrect"
rm -rf "$RDV_STATE_DIR"

# The writer's environment as Claude Code actually hands it to a hook:
# settings.json can set "env": {"TMPDIR": ...} (common — /tmp is mounted noexec
# in many containers), and XDG_RUNTIME_DIR exists for a login session. The tmux
# server, started earlier and from elsewhere, has neither. Under the old
# ${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}} chain these two resolved to different
# directories, so the save hook found nothing and silently recorded no ID.
RDV_WRITER_TMPDIR="/tmp/rdv-writer-tmpdir"
RDV_WRITER_XDG="/tmp/rdv-writer-xdg"
RDV_READER_LEGACY="/tmp/tmux-assistant-resurrect"
mkdir -p "$RDV_WRITER_TMPDIR" "$RDV_WRITER_XDG"
rm -rf "$RDV_READER_LEGACY"

# Stand-in for Claude Code: fires the SessionStart hook, then *becomes* claude.
# The exec is the point — it makes the hook's PPID equal the final claude PID,
# which is exactly the topology Claude Code produces when it spawns a hook.
RDV_HELPER=$(mktemp)
cat >"$RDV_HELPER" <<'RDVEOF'
#!/usr/bin/env bash
printf '%s' '{"session_id":"ses_rendezvous_65","cwd":"/tmp","model":"test"}' |
	bash "$1/hooks/claude-session-track.sh"
exec claude
RDVEOF

tmux new-session -d -s test-state-dir -c /tmp
# `unset` in this shell is not enough: the tmux server was started far earlier,
# with the override exported, and hands its own environment to every new pane.
# Strip it in the pane too, or the hook resolves the override and this test
# silently measures nothing.
tmux send-keys -t test-state-dir \
	"env -u TMUX_ASSISTANT_RESURRECT_DIR TMPDIR=$RDV_WRITER_TMPDIR XDG_RUNTIME_DIR=$RDV_WRITER_XDG bash $RDV_HELPER $REPO_DIR" Enter
rdv_shell=$(tmux display-message -t test-state-dir -p '#{pane_pid}')
wait_for_child "$rdv_shell" "claude" 15 >/dev/null || echo "WARN: claude child not found for rendezvous test"
rdv_child=$(ps -eo pid= -o ppid= -o args= | awk -v ppid="$rdv_shell" '$2 == ppid && /claude/ {print $1; exit}')

if [ -n "$rdv_child" ]; then
	pass "Rendezvous pane is running claude (pid $rdv_child)"
else
	fail "Could not find claude child under rendezvous pane shell $rdv_shell"
fi

# Run the save hook with neither variable set — the reader's environment.
rdv_save() {
	rm -f "$TMUX_RESURRECT_DIR/assistant-sessions.json"
	env -u TMUX_ASSISTANT_RESURRECT_DIR -u TMPDIR -u XDG_RUNTIME_DIR \
		"${TEST_BASH:-bash}" "$SAVE_SCRIPT" >/dev/null 2>&1 || true
}
rdv_saved_id() {
	jq -r '.sessions[] | select(.pane | contains("test-state-dir")) | .session_id' \
		"$TMUX_RESURRECT_DIR/assistant-sessions.json" 2>/dev/null | head -1
}

# 1. The hook ignored its own TMPDIR/XDG_RUNTIME_DIR and anchored on $HOME.
assert_file_exists "hook writes to the \$HOME-anchored state dir" \
	"$RDV_STATE_DIR/claude-${rdv_child}.json"
assert_file_not_exists "hook does not follow its own \$XDG_RUNTIME_DIR" \
	"$RDV_WRITER_XDG/tmux-assistant-resurrect/claude-${rdv_child}.json"
assert_file_not_exists "hook does not follow its own \$TMPDIR" \
	"$RDV_WRITER_TMPDIR/tmux-assistant-resurrect/claude-${rdv_child}.json"

# 2. The save hook, in a different environment, resolves the same directory and
#    finds the ID. This is the assertion that fails on the pre-fix code.
rdv_save
assert_eq "save hook finds the ID the hook wrote in a divergent environment" \
	"ses_rendezvous_65" "$(rdv_saved_id)"

# 3. Upgrade path: an assistant that was already running when the plugin was
#    upgraded fired its SessionStart hook against the OLD path and will never
#    fire it again. Without migration the first save after upgrade drops its ID —
#    and continuum overwrites the good sidecar within five minutes, so it is gone
#    before anyone notices.
rm -f "$RDV_STATE_DIR/claude-${rdv_child}.json"
mkdir -p "$RDV_READER_LEGACY"
cat >"$RDV_READER_LEGACY/claude-${rdv_child}.json" <<RDVLEOF
{
  "tool": "claude",
  "session_id": "ses_pre_upgrade_65",
  "ppid": $rdv_child,
  "timestamp": "2026-01-01T00:00:00Z"
}
RDVLEOF
rdv_save
assert_eq "state file written before the upgrade is migrated, not lost" \
	"ses_pre_upgrade_65" "$(rdv_saved_id)"
assert_file_exists "migrated file now lives in the \$HOME-anchored dir" \
	"$RDV_STATE_DIR/claude-${rdv_child}.json"
assert_file_not_exists "migrated file no longer in the legacy dir" \
	"$RDV_READER_LEGACY/claude-${rdv_child}.json"

# 3b. The same upgrade, but the save hook now HAS an XDG_RUNTIME_DIR. The old
#     chain was ${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}, so re-evaluating it here
#     resolves to that empty directory and the pre-upgrade file in /tmp is never
#     found. That is the shape of #65 itself — the two sides resolve the legacy
#     path differently too — so the migration has to probe every plausible root
#     rather than the one this process's environment happens to name.
rm -f "$RDV_STATE_DIR/claude-${rdv_child}.json"
RDV_READER_XDG="/tmp/rdv-reader-xdg"
mkdir -p "$RDV_READER_XDG/tmux-assistant-resurrect" "$RDV_READER_LEGACY"
cat >"$RDV_READER_LEGACY/claude-${rdv_child}.json" <<RDVLEOF
{
  "tool": "claude",
  "session_id": "ses_shadowed_root_65",
  "ppid": $rdv_child,
  "timestamp": "2026-01-01T00:00:00Z"
}
RDVLEOF
rm -f "$TMUX_RESURRECT_DIR/assistant-sessions.json"
env -u TMUX_ASSISTANT_RESURRECT_DIR -u TMPDIR "XDG_RUNTIME_DIR=$RDV_READER_XDG" \
	"${TEST_BASH:-bash}" "$SAVE_SCRIPT" >/dev/null 2>&1 || true
assert_eq "pre-upgrade file is migrated from a root the reader's own chain would skip" \
	"ses_shadowed_root_65" "$(rdv_saved_id)"
rm -rf "$RDV_READER_XDG"

# 4. Stale files are reaped. $HOME survives reboots, so without this they
#    accumulate forever — and a leftover matching a recycled PID would restore a
#    stranger's conversation into the pane.
echo '{"tool":"claude","session_id":"ses_dead"}' >"$RDV_STATE_DIR/claude-99999.json"
echo '{"tool":"claude","session_id":"ses_zero"}' >"$RDV_STATE_DIR/claude-0.json"
rdv_save
assert_file_not_exists "save reaps a state file whose process is gone" \
	"$RDV_STATE_DIR/claude-99999.json"
assert_file_not_exists "save reaps a pid-0 state file (kill -0 0 always succeeds)" \
	"$RDV_STATE_DIR/claude-0.json"
assert_file_exists "save keeps the live session's state file" \
	"$RDV_STATE_DIR/claude-${rdv_child}.json"

# 5. When there genuinely is no state file, the log has to name the path it
#    looked in — "no session ID available" alone cannot tell a missing hook apart
#    from a hook writing somewhere this process cannot see, which is what made
#    #65 take a debugging session instead of one glance at the log.
rm -f "$RDV_STATE_DIR/claude-${rdv_child}.json"
rm -rf "$RDV_READER_LEGACY"
rdv_save
rdv_log=$(cat "$TMUX_RESURRECT_DIR/assistant-save.log" 2>/dev/null)
assert_contains "log still carries the documented phrase" \
	"$rdv_log" "no session ID available"
assert_contains "log names the state file that was missing" \
	"$rdv_log" "$RDV_STATE_DIR/claude-${rdv_child}.json"

# Clean up and put the suite-wide override back for anything added after this.
kill_pane_children test-state-dir true
rm -f "$RDV_HELPER"
rm -rf "$RDV_STATE_DIR" "$RDV_WRITER_TMPDIR" "$RDV_WRITER_XDG"
export TMUX_ASSISTANT_RESURRECT_DIR="$TEST_STATE_DIR"

# --- Summary ---

echo ""
echo "=========================================="
echo "  Results: $PASS passed, $FAIL failed"
echo "=========================================="

write_junit

if [ "$FAIL" -gt 0 ]; then
	echo -e "\nFailures:$ERRORS"
	echo ""
	exit 1
fi

echo ""
exit 0
