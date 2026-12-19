#!/usr/bin/env bash
# shellcheck disable=SC2034  # per-tool variable families accessed via ${!var} dynamic expansion
# The tmux server may have been started with a limited PATH (e.g. via a
# systemd user service with a whitelisted runtime environment). That PATH
# is inherited by every hook this script runs in, so utilities like
# python3 — needed by Python-based session lookup methods (Codex + pi) —
# can be missing even though they are installed and work fine from an
# interactive shell. Augment PATH with common system locations so the
# hook context sees what the rest of the system sees.
if ! command -v python3 >/dev/null 2>&1; then
	for _dir in /run/current-system/sw/bin /opt/homebrew/bin /usr/local/bin /usr/bin; do
		if [ -x "$_dir/python3" ]; then
			PATH="$_dir:$PATH"
			break
		fi
	done
	unset _dir
fi

# tmux-resurrect save hook — collects assistant session IDs from all tmux panes.
# Writes a sidecar JSON file alongside resurrect's save files.
#
# Detection: inspects child processes of each tmux pane shell via ps.
# Session IDs: extracted from process args, hook state files, or tool-native files.
#
# Called automatically by tmux-resurrect after each save via:
#   set -g @resurrect-hook-post-save-all '/path/to/save-assistant-sessions.sh'

set -euo pipefail

# Sidecars can contain captured environment values and session identifiers.
# Keep every file this executable creates private, independently of the user's
# interactive-shell umask. Do not alter the caller's umask when tests source us.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	umask 077
fi

# Source shared detection library (detect_tool, pane_has_assistant, posix_quote)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-detect.sh
source "$SCRIPT_DIR/lib-detect.sh"
# shellcheck source=lib-log.sh
source "$SCRIPT_DIR/lib-log.sh"
# shellcheck source=lib-replay.sh
source "$SCRIPT_DIR/lib-replay.sh"

# Directory of helper Python programs. These live as standalone files (rather
# than inline heredocs) so python3 receives them via argv instead of a shell
# heredoc pipe. On bash >= 5.1 a heredoc/here-string is written to a pipe
# *before* the reader is exec'd; if the pipe buffer cannot grow (e.g. macOS
# under pipe-KVA pressure) that pre-fork write blocks forever, hanging the save
# hook. Delivering programs via argv sidesteps that failure mode entirely.
PY_DIR="$SCRIPT_DIR/py"

# Shared with the SessionStart/SessionEnd hooks, which write and delete these
# files from the assistant's process environment rather than the tmux server's.
STATE_DIR="$(assistant_state_dir)"

# Panes where a tool was detected but neither a session ID nor an authorized
# relaunch command could be resolved. Such a pane is dropped from the sidecar;
# without this the save reports plain success and the loss is easy to miss.
UNRESOLVED_PANES=0
# Follow tmux-resurrect's own save-dir resolution (see resurrect_data_dir in
# lib-detect.sh) instead of hardcoding ~/.tmux/resurrect, so our sidecar lands
# next to resurrect's saves on both legacy and XDG installs.
RESURRECT_DIR="$(resurrect_data_dir)"
OUTPUT_FILE="${RESURRECT_DIR}/assistant-sessions.json"
LOG_FILE="${RESURRECT_DIR}/assistant-save.log"
CAPTURE_ENV=$(tmux show-option -gqv @assistant-resurrect-capture-env 2>/dev/null || true)
DROP_FLAGS=$(tmux show-option -gqv @assistant-resurrect-drop-flags 2>/dev/null || true)
DROP_ENV=$(tmux show-option -gqv @assistant-resurrect-drop-env 2>/dev/null || true)
RELAUNCH_ENABLED=$(tmux show-option -gqv @assistant-resurrect-relaunch 2>/dev/null || true)
RELAUNCH_ENABLED="${RELAUNCH_ENABLED:-on}"
RELAUNCH_LEDGER_FILE="${RESURRECT_DIR}/assistant-relaunch-candidates.json"
RELAUNCH_LEDGER_TMP=""

# Watchdog deadline (seconds). Defense-in-depth: even without heredoc pipes, a
# subprocess (python3 on a locked sqlite, a stat on a slow filesystem, a wedged
# tmux call) could still hang the save hook. The watchdog guarantees bounded
# completion and prevents blocked processes from accumulating. Configurable via
# the tmux option or the env var; set to 0 to disable. Default: 60s (continuum
# saves every 5 min, and a normal save finishes in a few seconds even at scale).
SAVE_TIMEOUT=$(tmux show-option -gqv @assistant-resurrect-save-timeout 2>/dev/null || true)
SAVE_TIMEOUT="${SAVE_TIMEOUT:-${ASSISTANT_RESURRECT_SAVE_TIMEOUT:-60}}"
case "$SAVE_TIMEOUT" in
'' | *[!0-9]*) SAVE_TIMEOUT=60 ;;
esac

# Shared with the SessionStart hook that writes what this reads; see the function.
ensure_assistant_state_dir "$STATE_DIR"
mkdir -p "$RESURRECT_DIR"

# Log rotation and log() live in lib-log.sh, shared with the restore hook.
open_assistant_log "$LOG_FILE" save

# Move state files left in any pre-$HOME default into the current state dir.
#
# Upgrades happen under a live tmux server: assistants that were already running
# fired their SessionStart hook against the old path and will not fire it again.
# Without this, the first save after upgrade records no session ID for any of
# them — and continuum overwrites the good sidecar within five minutes, so the
# IDs are gone before the user notices. Files whose assistants have since exited
# are harmless; reap_stale_state_files() clears them on the same pass.
migrate_legacy_state_files() {
	local rest
	rest=$(legacy_assistant_state_dirs)
	[ -n "$rest" ] || return 0

	local moved=0 sources="" legacy f nl=$'\n'
	# Walk the newline-separated list with parameter expansion. Deliberately not
	# `read` fed by a here-string: this script must contain no `<<<` at all (issue
	# #48 -- bash >= 5.1 writes one to a pipe before the reader is exec'd, and that
	# write can block forever under pipe-KVA pressure on macOS, hanging the hook).
	# test/run-tests.sh Test 11 greps for the construct and fails the build.
	while [ -n "$rest" ]; do
		legacy="${rest%%"$nl"*}"
		if [ "$legacy" = "$rest" ]; then
			rest=""
		else
			rest="${rest#*"$nl"}"
		fi

		[ -n "$legacy" ] || continue
		[ -d "$legacy" ] || continue
		# /tmp/tmux-assistant-resurrect is world-writable-parent and unscoped by uid:
		# on a shared box it may be another user's directory, or a symlink planted
		# where one was expected. Either way it holds nothing of ours to migrate --
		# our own pre-upgrade hook could not have written into it.
		[ -L "$legacy" ] && continue
		[ -O "$legacy" ] || continue

		local moved_here=0 dest
		for f in "$legacy"/claude-*.json "$legacy"/cursor-*.json "$legacy"/opencode-*.json; do
			[ -f "$f" ] || continue
			[ -O "$f" ] || continue

			dest="$STATE_DIR/$(basename "$f")"
			# Two files can claim one PID: a leftover whose PID was recycled, or the
			# same PID seen at two pre-upgrade roots. Neither the destination's mere
			# existence nor a root's probe position says which is current, so mtime
			# decides -- the hook writes just after its assistant starts, so the newer
			# file belongs to whoever holds the PID now. Always preferring $dest can
			# drop the only good copy and leave reap_stale_state_files() to delete the
			# stale one it kept. `-nt` is a bash builtin, so this costs no fork.
			if [ -e "$dest" ] && [ ! "$f" -nt "$dest" ]; then
				# `|| true` for the same reason as the `mv` below: under `set -e` a
				# bare `rm -f` that cannot unlink (a legacy root gone read-only) would
				# abort the save before assistant-sessions.json is written. Leaving the
				# older duplicate behind costs nothing — the destination already holds
				# the copy that wins.
				rm -f "$f" 2>/dev/null || true
				continue
			fi

			# `|| true` is load-bearing under `set -e`: a bare mv that fails -- a
			# read-only state dir, a cross-device legacy root -- would abort the whole
			# save before assistant-sessions.json is written, turning a skippable file
			# into total data loss for every pane. Failure here just leaves the file
			# where it is for the next save to retry.
			#
			# Not `mv -n`: the two userlands disagree on what a refusal even is (BSD
			# exits 0, GNU coreutils exits 1, so under `set -e` a perfectly normal
			# refusal would kill the hook on Linux), and it cannot express the
			# replace-the-stale-one case above anyway. The narrow window it would have
			# guarded -- a SessionStart hook writing $dest between the check and the
			# rename -- is bounded instead: rename preserves the source's mtime, so
			# reap_stale_state_files(), which main() runs on the next line, drops a
			# mis-migrated file on this same pass. The race costs a missing session ID,
			# never a wrong one.
			mv -f "$f" "$dest" 2>/dev/null || true
			[ -e "$f" ] || moved_here=$((moved_here + 1))
		done
		# Best-effort: only succeeds once the directory is empty, which is what we want.
		rmdir "$legacy" 2>/dev/null || true

		if [ "$moved_here" -gt 0 ]; then
			moved=$((moved + moved_here))
			sources="$sources $legacy"
		fi
	done

	[ "$moved" -gt 0 ] && log "migrated $moved state file(s) from legacy state dir(s):$sources"
	return 0
}

# Remove state files whose process is gone.
#
# The SessionEnd hook deletes a session's own file, but it never runs on SIGKILL,
# OOM, a crash, or a closed terminal. Under the old $TMPDIR/$XDG_RUNTIME_DIR
# default those leftovers were cleared at reboot; $HOME persists, so the save hook
# sweeps them itself. This bounds growth and, more importantly, shrinks the window
# in which a recycled PID matches an unrelated assistant's stale file and restores
# the wrong conversation.
#
# The PID comes from the filename (our own hooks write claude-<pid>.json), so the
# liveness check costs no forks — `kill -0` is a builtin. Files not matching the
# pattern are left alone rather than deleted, and the numeric guard mirrors
# `just clean`: without it a corrupt `pid: 0` file would survive forever, because
# `kill -0 0` signals the caller's own process group and always succeeds.
reap_stale_state_files() {
	local reaped=0 f base pid stale
	for f in "$STATE_DIR"/claude-*.json "$STATE_DIR"/cursor-*.json "$STATE_DIR"/opencode-*.json "$STATE_DIR"/rovo-*.json; do
		[ -f "$f" ] || continue
		base=$(basename "$f")
		pid="${base#*-}"
		pid="${pid%.json}"
		stale=0
		if ! [[ "$pid" =~ ^[0-9]+$ ]] || [ "$pid" -le 1 ]; then
			stale=1
		elif ! kill -0 "$pid" 2>/dev/null; then
			stale=1
		# The PID is live — but is it still the same process? $HOME survives
		# reboots, and after a reboot every PID is recycled, so a leftover file
		# can land on an unrelated assistant and restore a stranger's
		# conversation into the pane. Same test as the Copilot lock: the hook
		# writes just after the assistant starts, so a file older than the
		# process claiming it belongs to a dead predecessor.
		elif _file_predates_process "$f" "$pid"; then
			stale=1
		fi
		[ "$stale" -eq 1 ] || continue

		# Tested rather than bare, for the same reason the `mv` in
		# migrate_legacy_state_files() carries `|| true`: this script runs under
		# `set -e`, and `rm -f` still fails on a file it cannot unlink (an
		# unwritable $STATE_DIR, an immutable file). A bare one would abort the
		# save before assistant-sessions.json is written, losing every pane's
		# session ID over one undeletable leftover. Counting only on success also
		# keeps the log honest — "reaped 3" must not include files still on disk.
		if rm -f "$f" 2>/dev/null; then
			reaped=$((reaped + 1))
		fi
	done
	[ "$reaped" -gt 0 ] && log "reaped $reaped stale state file(s)"
	return 0
}

# Explain where the save hook looked when it came up empty.
#
# "no session ID available" on its own is indistinguishable between "the hook
# never ran", "the hook ran but wrote somewhere this process cannot see" (the
# writer/reader path mismatch of issue #65) and "this assistant genuinely has no
# ID yet". Naming the path turns that into a one-look diagnosis.
missing_session_hint() {
	local tool="$1" pid="$2" state_file=""
	case "$tool" in
	claude) state_file="$STATE_DIR/claude-${pid}.json" ;;
	cursor) state_file="$STATE_DIR/cursor-${pid}.json" ;;
	opencode) state_file="$STATE_DIR/opencode-${pid}.json" ;;
	*)
		echo "(no session ID in args)"
		return
		;;
	esac

	if [ -f "$state_file" ]; then
		echo "(state file $state_file holds no session_id; no session ID in args)"
		return
	fi

	# A live assistant in the pane but not one state file anywhere is the
	# signature of a path mismatch: the hook wrote to a directory this process
	# resolves differently.
	local found=""
	for found in "$STATE_DIR"/*.json; do
		[ -e "$found" ] && break
		found=""
	done
	if [ -z "$found" ]; then
		echo "(no $state_file, and no state files at all in $STATE_DIR — is the $tool hook installed, and does it resolve the same state dir? override both sides with TMUX_ASSISTANT_RESURRECT_DIR)"
	else
		echo "(no $state_file; no session ID in args)"
	fi
}

USED_CODEX_SESSION_IDS=""
USED_PI_SESSION_IDS=""
USED_OMP_SESSION_IDS=""
USED_CLAUDE_SESSION_IDS=""
RESERVED_CLAUDE_SESSION_IDS=""

# --- Session ID extraction ---

get_claude_session() {
	local claude_pid="$1"
	local args="$2"
	local cwd="${3:-}"
	local allow_transcript_fallback="${4:-1}"

	# Method 1: SessionStart hook state file (keyed by Claude PID).
	# The hook walks up the process tree to find the main 'claude' process,
	# so the state file is named claude-{claude_pid}.json.
	local state_file="$STATE_DIR/claude-${claude_pid}.json"
	if [ -f "$state_file" ]; then
		local sid
		sid=$(jq -r '.session_id // empty' "$state_file" 2>/dev/null || true)
		if [ -n "$sid" ]; then
			echo "$sid"
			return
		fi
	fi

	# Method 2: session selector in process args (chicken-and-egg fallback).
	# After restore, claude is launched as `claude --resume <session_id>`, and
	# `claude --session-id <uuid>` names the session up front the same way.
	# If the SessionStart hook hasn't fired yet, the ID is still in the args.
	#
	# _arg_value is the same helper get_omp_session already uses. It handles
	# both `--flag <id>` and `--flag=<id>`, and it will not mistake a following
	# option for the value -- the old regex read `claude --resume --model opus`
	# as the session ID `--model`. Two calls rather than one so --resume keeps
	# precedence when both flags are present, as it did before.
	local sid
	sid=$(_arg_value "$args" --resume)
	[ -n "$sid" ] || sid=$(_arg_value "$args" --session-id)
	if [ -n "$sid" ]; then
		echo "$sid"
		return
	fi

	# Method 3: cwd-scoped transcript (last-resort fallback).
	# Claude stores transcripts under
	#   $CLAUDE_CONFIG_DIR/projects/<encoded-cwd>/<session-id>.jsonl
	# (default config root: ~/.claude). The helper mirrors Claude's exact
	# JavaScript cwd encoding, including UTF-16 semantics and its long-path hash,
	# then selects the most recently modified non-empty transcript. Transcript
	# existence is also the resumability gate: before Claude writes content there
	# is nothing useful for `--resume` to restore.
	#
	# Limitation: this is not PID-specific. Two bare Claude instances in the same
	# cwd with unavailable state files can both resolve to the newest transcript.
	# Defer it to resolver pass 2 so PID-specific state from every candidate gets
	# first chance.
	if [ "$allow_transcript_fallback" = "1" ] && [ -n "$cwd" ] && command -v python3 >/dev/null 2>&1; then
		local config_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
		sid=$(python3 "$PY_DIR/claude_transcript.py" "$config_dir" "$cwd" \
			"$USED_CLAUDE_SESSION_IDS$RESERVED_CLAUDE_SESSION_IDS" 2>/dev/null || true)
		if [ -n "$sid" ]; then
			echo "$sid"
			return
		fi
	fi
}

get_cursor_session() {
	local cursor_pid="$1"
	local args="$2"

	# Cursor's user-level sessionStart hook receives the stable session_id and
	# runs for both new sessions and in-process session switches. The hook maps
	# it to the owning CLI PID; desktop Cursor invocations are ignored by the
	# hook because they have no `agent` / `cursor-agent` ancestor.
	local state_file="$STATE_DIR/cursor-${cursor_pid}.json"
	local sid=""
	if [ -f "$state_file" ]; then
		sid=$(jq -r '.session_id // .conversation_id // empty' "$state_file" 2>/dev/null || true)
		if [ -n "$sid" ]; then
			printf '%s\n' "$sid"
			return 0
		fi
	fi

	# Chicken-and-egg fallback immediately after restore, before sessionStart
	# has run. Both current `agent` and legacy `cursor-agent` accept either
	# --resume=<id> or --resume <id>.
	sid=$(_arg_value "$args" --resume)
	[ -n "$sid" ] && printf '%s\n' "$sid"
}

cursor_binary_from_args() {
	local args="$1" reglob="" binary=""
	case "$-" in *f*) ;; *) reglob=1 ;; esac
	set -f
	# shellcheck disable=SC2086 # deliberate tokenization of flattened ps argv
	set -- $args
	if [ -n "$reglob" ]; then set +f; fi
	[ "$#" -gt 0 ] || return 0
	binary="${1##*/}"
	case "$binary" in
	agent | cursor-agent) printf '%s\n' "$binary" ;;
	node | nodejs | bun | deno | bash | sh | dash | ksh | zsh)
		[ "$#" -gt 1 ] || return 0
		case "${2##*/}" in agent | cursor-agent) printf '%s\n' "${2##*/}" ;; esac
		;;
	esac
}

# --- GitHub Copilot CLI ---
#
# A live Copilot session marks its own state directory with an
# `inuse.<pid>.lock` file (whose content is the same PID):
#
#   $COPILOT_HOME/session-state/<uuid>/inuse.<native-pid>.lock
#
# That is a PID -> session-ID mapping resolvable with one glob: no /proc, no
# lsof, no platform branch, and it works on native Windows too. The lock is
# written at TUI startup, before the first prompt. Copilot can leave the prior
# session's lock behind after an in-process `/resume`, so when one PID has
# multiple valid locks the newest lock is authoritative.
#
# Authenticated sessions may also open a per-session `session.db`, but that is
# not available in the pre-auth contract and mapping it to a PID needs
# platform-specific process inspection. The lock is the portable primary
# contract. test/copilot-contract-test.sh pins it against the real binary.

# COPILOT_HOME replaces the whole ~/.copilot path (same convention as GROK_HOME).
# The deprecated `--config-dir <path>` does the same thing per process and is
# still honored by 1.0.78 -- a session launched with it writes its lock there and
# nothing at all under ~/.copilot -- so it wins when present in the candidate's
# argv. Callers that have no argv handy may omit it.
copilot_session_state_dir() {
	local args="${1:-}"
	local pid="${2:-}"
	local root=""
	local tail=""
	case " $args " in
	*" --config-dir="*) tail="${args##*--config-dir=}" ;;
	*" --config-dir "*) tail="${args##*--config-dir }" ;;
	esac
	if [ -n "$tail" ]; then
		# `ps` has flattened the quoting, so a root containing spaces arrives as
		# several tokens. Prefer the longest prefix that is actually a directory
		# holding a session-state/, then fall back to the first token.
		local candidate="$tail"
		root="${tail%% *}"
		while [ -n "$candidate" ]; do
			if [ -d "$candidate/session-state" ]; then
				root="$candidate"
				break
			fi
			case "$candidate" in
			*" "*) candidate="${candidate% *}" ;;
			*) break ;;
			esac
		done
	fi
	# A tmux hook does not inherit the interactive shell's environment, so a
	# COPILOT_HOME exported from a shell profile is invisible here and the
	# session would be silently skipped. Read it from the Copilot process itself
	# where the kernel allows it (Linux/WSL). macOS cannot read another
	# process's environment unprivileged -- documented, same as capture-env.
	if [ -z "$root" ] && [ -n "$pid" ]; then
		root=$(_copilot_home_from_process "$pid")
	fi
	[ -n "$root" ] || root="${COPILOT_HOME:-$HOME/.copilot}"
	echo "$root/session-state"
}

_copilot_home_from_process() {
	_process_env_var "$1" COPILOT_HOME
}

# One variable from a live process's environment (Linux/WSL /proc only; empty
# elsewhere or when the process is gone). A tmux hook does not inherit the
# interactive shell's environment, so a state-root override exported from a
# shell profile is invisible here unless it is read from the process itself.
# ASSISTANT_PROC_ROOT is a test seam so the hermetic suites can exercise this
# without a live process; production always reads the real /proc.
_process_env_var() {
	local pid="$1" name="$2"
	[ -n "$pid" ] || return 0
	local environ_file="${ASSISTANT_PROC_ROOT:-/proc}/${pid}/environ"
	# Open first: the process may exit between detection and inspection.
	{ exec 3<"$environ_file"; } 2>/dev/null || return 0
	local entry
	while IFS= read -r -d '' entry; do
		case "$entry" in
		"$name"=?*)
			printf '%s' "${entry#"$name"=}"
			break
			;;
		esac
	done <&3
	exec 3<&-
	return 0
}

# Codex's state root: CODEX_HOME replaces the whole ~/.codex path (Codex's own
# convention, same shape as COPILOT_HOME / GROK_HOME). The candidate process's
# value wins where it can be read; the hook's own environment is the fallback.
codex_home() {
	local pid="${1:-}" root=""
	root=$(_process_env_var "$pid" CODEX_HOME)
	[ -n "$root" ] || root="${CODEX_HOME:-$HOME/.codex}"
	printf '%s\n' "$root"
}

# OpenCode's SQLite database lives under XDG_DATA_HOME; resolved the same way.
opencode_data_home() {
	local pid="${1:-}" data_home=""
	data_home=$(_process_env_var "$pid" XDG_DATA_HOME)
	[ -n "$data_home" ] || data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
	printf '%s\n' "$data_home"
}

opencode_db_file() {
	printf '%s/opencode/opencode.db\n' "$(opencode_data_home "${1:-}")"
}

# 8-4-4-4-12 hex. Glob-only so it costs no fork: the character class rejects
# anything but hex digits and dashes, and the `?` runs pin the dash positions.
_copilot_is_uuid() {
	[ "${#1}" -eq 36 ] || return 1
	case "$1" in
	*[!0-9a-fA-F-]*) return 1 ;;
	????????-????-????-????-????????????) return 0 ;;
	esac
	return 1
}

# Portable file mtime in epoch seconds: GNU stat, then BSD stat.
_file_mtime_epoch() {
	stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null
}

# Portable high-resolution recency key: GNU stat first, then BSD stat.
# mtime orders normal session switches; ctime breaks ties when two lock mtimes
# land in the same second or are made equal by a filesystem/tooling quirk.
_file_recency_key() {
	LC_ALL=C stat -c '%y|%z' "$1" 2>/dev/null ||
		LC_ALL=C stat -f '%Fm|%Fc' "$1" 2>/dev/null
}

# Is a file that was written at process start older than the process now holding
# that PID? If so it belongs to a dead predecessor whose PID has been recycled,
# and trusting it would map the new process onto the dead session. Advisory: when
# either timestamp is unavailable, report "not stale" rather than lose a real
# session.
_file_predates_process() {
	local file="$1" pid="$2"
	local file_mtime proc_start
	file_mtime=$(_file_mtime_epoch "$file")
	[ -n "$file_mtime" ] || return 1
	proc_start=$(get_process_start_epoch "$pid")
	[ -n "$proc_start" ] || return 1
	# Slack: the macOS start time is derived from second-granular elapsed time.
	[ "$file_mtime" -lt "$((proc_start - 5))" ]
}

# A SIGKILLed Copilot leaves its lock behind. If that PID is later recycled by a
# new Copilot, the stale lock would map the new process onto the dead session.
# The lock is written at session start, so one older than the process claiming
# it is stale.
_copilot_lock_is_live() {
	! _file_predates_process "$1" "$2"
}

get_copilot_session_from_lock() {
	local child_pid="$1"
	local args="${2:-}"
	local state_dir="${3:-}"
	local lock sid recorded lock_key
	local newest_sid="" newest_key="" fallback_sid=""
	[ -n "$state_dir" ] || state_dir=$(copilot_session_state_dir "$args" "$child_pid")
	[ -d "$state_dir" ] || return 0

	for lock in "$state_dir"/*/"inuse.${child_pid}.lock"; do
		[ -f "$lock" ] || continue
		sid="${lock%/*}"
		sid="${sid##*/}"
		_copilot_is_uuid "$sid" || continue
		# Resumability gate. The lock appears at TUI startup, but Copilot only
		# writes session.db (and events.jsonl) once the session has real
		# content, and only such a session can be resumed -- `--resume=<uuid>`
		# on a still-empty one exits with "No session, task, or name matched".
		# Saving it would replay a command that errors in the user's pane, so
		# treat "no session.db yet" as "nothing to save yet".
		[ -f "${lock%/*}/session.db" ] || continue
		# The lock records its owner; a mismatch means we misread the layout.
		recorded=""
		IFS= read -r recorded <"$lock" 2>/dev/null || true
		[ -z "$recorded" ] || [ "$recorded" = "$child_pid" ] || continue
		_copilot_lock_is_live "$lock" "$child_pid" || continue
		[ -n "$fallback_sid" ] || fallback_sid="$sid"
		lock_key=$(_file_recency_key "$lock")
		[ -n "$lock_key" ] || continue
		if [ -z "$newest_key" ] || [[ "$lock_key" > "$newest_key" ]]; then
			newest_key="$lock_key"
			newest_sid="$sid"
		fi
	done
	[ -n "$newest_sid" ] && echo "$newest_sid" || echo "$fallback_sid"
	return 0
}

get_copilot_session() {
	local child_pid="$1"
	local args="$2"
	local allow_args_fallback="${3:-1}"
	local state_dir="${4:-}"
	local sid=""
	[ -n "$state_dir" ] || state_dir=$(copilot_session_state_dir "$args" "$child_pid")

	# Primary: PID-specific, platform-independent, and current after /resume.
	sid=$(get_copilot_session_from_lock "$child_pid" "$args" "$state_dir")
	if [ -n "$sid" ]; then
		echo "$sid"
		return 0
	fi

	# Fallback: explicit session selector in argv. Covers the startup window
	# before the lock exists and setups where the state root is unreadable.
	# Deferred to resolver pass 2 so a stale npm-loader argv cannot beat a live
	# lock held by the native child.
	[ "$allow_args_fallback" = "1" ] || return 0
	local uuid='\([0-9a-fA-F]\{8\}-[0-9a-fA-F]\{4\}-[0-9a-fA-F]\{4\}-[0-9a-fA-F]\{4\}-[0-9a-fA-F]\{12\}\)'
	local flag
	for flag in '--session-id' '--resume' '-r'; do
		sid=$(echo "$args" | sed -n "s/.*${flag}[= ] *$uuid.*/\1/p")
		if [ -n "$sid" ]; then
			# Same resumability gate as the lock path. `copilot --session-id
			# <uuid>` on a blank TUI puts a UUID in argv long before the session
			# can be resumed, so without this the fallback happily saves one
			# that restore can only fail on.
			[ -f "$state_dir/$sid/session.db" ] || continue
			echo "$sid"
			return 0
		fi
	done
	return 0
}

# Major version of the OpenCode binary a pane is running, or nothing when it
# cannot be determined. The running executable is checked rather than PATH:
# a package upgrade replaces PATH's binary while the pane keeps the old one,
# and Homebrew deletes the old Cellar directory, so its path is read first.
# Linux marks a replaced binary "<path> (deleted)"; /proc/<pid>/exe still
# executes the retained inode, so it is what gets probed.
opencode_pane_major_version() {
	local pid="$1" exe="" run_exe="" version=""
	[ -n "$pid" ] || return 0
	if [ -e "/proc/${pid}/exe" ]; then
		exe=$(readlink "/proc/${pid}/exe" 2>/dev/null || true)
		case "$exe" in
		*' (deleted)')
			exe=${exe% (deleted)}
			run_exe="/proc/${pid}/exe"
			;;
		esac
	elif command -v lsof >/dev/null 2>&1; then
		exe=$(lsof -a -p "$pid" -d txt -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)
	fi
	[ -n "$exe" ] || return 0
	case "$exe" in
	*/opencode/[0-9]*/bin/*)
		version=${exe##*/opencode/}
		version=${version%%/*}
		;;
	*)
		run_exe=${run_exe:-$exe}
		[ -x "$run_exe" ] || return 0
		version=$("$run_exe" --version 2>/dev/null) || return 0
		;;
	esac
	case "$version" in *$'\n'*) return 0 ;; esac
	version=${version#opencode }
	version=${version#v}
	version=${version%%.*}
	case "$version" in
	'' | *[!0-9]*) return 0 ;;
	esac
	printf '%s\n' "$version"
}

get_opencode_session() {
	local child_pid="$1"
	local args="$2"
	local cwd="${3:-}"
	local allow_db_fallback="${4:-1}"

	# Method 1: plugin state file, keyed by this exact PID. It names the session
	# the TUI shows *now*, so it must win over argv: every restored pane is
	# launched with `-s <id>`, and that launch-time value stays in the process
	# args after the user switches sessions in the TUI. Reading argv first saved
	# the session the pane started with instead of the one in view. (main's
	# batched state cache already resolves in this order; this keeps the direct
	# path -- jq < 1.7, or a failed batch read -- consistent with it.)
	local sid
	local state_file="$STATE_DIR/opencode-${child_pid}.json"
	if [ -f "$state_file" ]; then
		sid=$(jq -r '.session_id // empty' "$state_file" 2>/dev/null || true)
		if [ -n "$sid" ]; then
			echo "$sid"
			return
		fi
	fi

	# Method 2: -s flag in process args. Covers the window before the plugin
	# has written its file, and panes without the plugin.
	sid=$(echo "$args" | sed -n 's/.*-s \(ses_[A-Za-z0-9_]*\).*/\1/p')
	if [ -n "$sid" ]; then
		echo "$sid"
		return
	fi

	# Method 3: --session flag in process args (supports --session=<id> too)
	sid=$(echo "$args" | sed -n 's/.*--session[= ] *\(ses_[A-Za-z0-9_]*\).*/\1/p')
	if [ -n "$sid" ]; then
		echo "$sid"
		return
	fi

	# Method 4: SQLite database (version-resilient fallback).
	# OpenCode stores sessions in $XDG_DATA_HOME/opencode/opencode.db
	# (default ~/.local/share); see opencode_db_file().
	# Query the most recently updated session matching the pane's cwd.
	# Uses python3 (available on Linux and macOS) since sqlite3 CLI
	# is not always installed (e.g. missing on Ubuntu minimal).
	#
	# Limitation: this is NOT PID-specific. If two OpenCode instances run in
	# the same directory (both without -s flags and without plugin state files),
	# both panes get the most recently updated session ID — one of them will be
	# wrong. To avoid this, launch with explicit session IDs: opencode -s <id>.
	local db_file
	db_file=$(opencode_db_file "$child_pid")
	if [ "$allow_db_fallback" = "1" ] && [ -n "$cwd" ] && [ -f "$db_file" ] && command -v python3 >/dev/null 2>&1; then
		local db_rc=0
		sid=$(python3 "$PY_DIR/opencode_db.py" "$db_file" "$cwd" 2>/dev/null) || db_rc=$?
		if [ "$db_rc" -eq 3 ]; then
			local pane_major
			pane_major=$(opencode_pane_major_version "$child_pid")
			sid=$(python3 "$PY_DIR/opencode_db.py" "$db_file" "$cwd" "${pane_major:-unknown}" 2>/dev/null || true)
		fi
		if [ -n "$sid" ]; then
			echo "$sid"
			return
		fi
	fi
}

get_codex_session() {
	local child_pid="$1"
	local args="$2"
	local cwd="${3:-}"

	local codex_root
	codex_root=$(codex_home "$child_pid")

	# Method 1: session-tags.jsonl (written by Codex at runtime)
	local tags_file="${codex_root}/session-tags.jsonl"
	if [ -f "$tags_file" ]; then
		local sid
		sid=$(grep "\"pid\": *${child_pid}[,}]" "$tags_file" 2>/dev/null |
			tail -1 |
			jq -r '.session // empty' 2>/dev/null || true)
		if [ -n "$sid" ]; then
			echo "$sid"
			return
		fi
	fi

	# Method 2: resume arg in process args (chicken-and-egg fallback)
	# After restore, codex is launched as `codex resume <session_id>`.
	local sid
	sid=$(_codex_resume_arg "$args" "$child_pid")
	if [ -n "$sid" ]; then
		echo "$sid"
		return
	fi

	# Method 3: Codex thread state DB (Codex >= ~0.118 persist state in
	# SQLite: $CODEX_HOME/state_*.sqlite, table `threads`, columns id/cwd/
	# updated_at/archived).  This is the canonical current source — codex
	# writes a `threads` row per session and bumps `updated_at` on every
	# user turn.  A long-lived session that started days ago keeps its
	# same `id` in this table even though no new rollout JSONL is ever
	# written, which is exactly the case Method 4 misses.
	#
	# Strategy: among threads matching our process's cwd that are unarchived
	# and have been updated during this process's lifetime, pick the most
	# recently updated one that isn't already assigned to another pane.
	#
	# The DB file is versioned (state_5.sqlite, bumping on schema changes).
	# We glob for state_*.sqlite inside python3 (avoids `ls -t` pipe and
	# handles spaces in paths cleanly) and pick the newest by mtime.
	if [ -n "$cwd" ] && command -v python3 >/dev/null 2>&1; then
		local process_start
		process_start=$(get_process_start_epoch "$child_pid")
		sid=$(
			USED_CODEX_SESSION_IDS="$USED_CODEX_SESSION_IDS" python3 "$PY_DIR/codex_state_db.py" "$codex_root" "$cwd" "$process_start" 2>/dev/null || true
		)
		if [ -n "$sid" ]; then
			echo "$sid"
			return
		fi
	fi

	# Method 4: Codex rollout session files (Codex ~0.100-0.117 wrote
	# these; newer versions have moved to SQLite, see Method 3).
	# Releases in that window persisted session metadata under
	# $CODEX_HOME/sessions/*/*.jsonl and included a session_meta record
	# with both id and cwd.
	# We rank candidates by:
	# - matching cwd
	# - preferring session IDs not already assigned during this save
	# - preferring sessions created before the current process start time
	# - preferring sessions closest to the current process start time
	# - preferring recently modified rollout files
	local sessions_root="${codex_root}/sessions"
	if [ -n "$cwd" ] && [ -d "$sessions_root" ] && command -v python3 >/dev/null 2>&1; then
		local process_start
		process_start=$(get_process_start_epoch "$child_pid")
		sid=$(
			USED_CODEX_SESSION_IDS="$USED_CODEX_SESSION_IDS" python3 "$PY_DIR/codex_rollout.py" "$sessions_root" "$cwd" "$process_start" 2>/dev/null || true
		)
		if [ -n "$sid" ]; then
			echo "$sid"
			return
		fi
	fi
}

# Session id given to codex's `resume` subcommand, or nothing.
#
# Token-based rather than a regex over the flattened line: `resume` must be the
# first positional after the binary, and its argument must not be an option.
# The old `.*resume  *\([A-Za-z0-9_-]*\)` regex accepted a leading dash, so
# `codex resume --last` (the picker, no id at all) saved the session id
# `--last`, which restore then rejected -- and because an argv hit short-
# circuits the SQLite/rollout lookups, the pane was never recovered. It also
# matched the word "resume" inside a prompt.
#
# Exact argv from /proc is preferred where the kernel still has the boundaries
# (Linux/WSL). On the flattened `ps` line a quoted value such as
# `-C '/tmp/My Project'` arrives as several bare tokens, so there every bare
# token after a value-taking option is read as that value's continuation until
# the next option or `resume`. That keeps the id for the common case and only
# misreads a prompt that both follows a valued option and contains the word
# "resume" -- the residual limit of a flattened argv.
#
# Usage: _codex_resume_arg <flattened_args> [pid]
_codex_resume_arg() {
	local args="$1" pid="${2:-}" tok reglob=""
	local -a exact_argv=()
	if [ -n "$pid" ]; then
		while IFS= read -r -d '' tok; do
			exact_argv[${#exact_argv[@]}]="$tok"
		done < <(_exact_argv "$pid" codex)
	fi
	if [ "${#exact_argv[@]}" -gt 0 ]; then
		_codex_resume_from_tokens 1 "${exact_argv[@]}"
		return 0
	fi

	case "$-" in *f*) ;; *) reglob=1 ;; esac
	set -f
	# shellcheck disable=SC2086 # deliberate tokenization of flattened ps argv
	set -- $args
	[ -n "$reglob" ] && set +f
	# Drop everything up to the binary, and a repeated script path after it
	# (`node /opt/codex ...`, `codex /usr/local/bin/codex ...`).
	while [ "$#" -gt 0 ]; do
		tok="$1"
		shift
		[ "${tok##*/}" = "codex" ] && break
	done
	if [ "$#" -gt 0 ] && [ "${1##*/}" = "codex" ]; then shift; fi
	[ "$#" -gt 0 ] || return 0
	_codex_resume_from_tokens 0 "$@"
}

# Usage: _codex_resume_from_tokens <exact:0|1> <tokens after the binary>...
_codex_resume_from_tokens() {
	local exact="$1" tok value_flags skip=0 want_id=0 in_value=0
	shift
	value_flags=" $(_discover_option_value_flags codex) "
	for tok in "$@"; do
		if [ "$want_id" -eq 1 ]; then
			# `resume --last` / `resume --all` are pickers with no id.
			case "$tok" in
			-*) return 0 ;;
			*)
				printf '%s\n' "$tok"
				return 0
				;;
			esac
		fi
		if [ "$skip" -eq 1 ]; then
			skip=0
			[ "$exact" -eq 1 ] || in_value=1
			continue
		fi
		case "$tok" in
		--*=* | -?=*) in_value=0 ;;
		-*)
			in_value=0
			case "$value_flags" in *" $tok "*) skip=1 ;; esac
			;;
		resume) want_id=1 ;;
		*) [ "$in_value" -eq 1 ] || return 0 ;; # a positional that is not the subcommand
		esac
	done
	return 0
}

_arg_value() {
	local args="$1"
	shift
	# Disable pathname expansion while splitting: an argv value containing a
	# glob char (e.g. `--cwd '*'`) would otherwise expand against the cwd and
	# resolve the wrong session directory. Preserve the caller's noglob state
	# so we never re-enable globbing for a caller that had it off.
	local -a words
	local _had_noglob=0
	case $- in *f*) _had_noglob=1 ;; esac
	set -f
	# shellcheck disable=SC2206  # deliberate word-split of argv string; globbing disabled above
	words=($args)
	[ "$_had_noglob" = 1 ] || set +f
	local i n word flag next
	n=${#words[@]}
	for ((i = 0; i < n; i++)); do
		word="${words[$i]}"
		for flag in "$@"; do
			case "$word" in
			"$flag="*)
				echo "${word#*=}"
				return
				;;
			"$flag")
				next=$((i + 1))
				if [ "$next" -lt "$n" ]; then
					case "${words[$next]}" in
					-*) ;;
					*)
						echo "${words[$next]}"
						return
						;;
					esac
				fi
				;;
			esac
		done
	done
	return 0
}

resolve_path_against() {
	local base="$1"
	local path="$2"
	case "$path" in
	/*)
		echo "$path"
		;;
	*)
		if command -v python3 >/dev/null 2>&1; then
			python3 "$PY_DIR/resolve_path.py" "$base" "$path"
		else
			echo "${base%/}/$path"
		fi
		;;
	esac
}

jsonl_session_id_from_file() {
	local session_file="$1"
	[ -f "$session_file" ] || return 0
	command -v python3 >/dev/null 2>&1 || return 0
	python3 "$PY_DIR/jsonl_header_sid.py" "$session_file"
}

select_jsonl_session_id() {
	local child_pid="$1"
	local cwd="$2"
	local used_ids="$3"
	shift 3
	[ -n "$cwd" ] || return 0
	[ "$#" -gt 0 ] || return 0
	command -v python3 >/dev/null 2>&1 || return 0

	local process_start
	process_start=$(get_process_start_epoch "$child_pid")
	python3 "$PY_DIR/select_jsonl_session.py" "$cwd" "$process_start" "$used_ids" "$@"
}

get_pi_session() {
	local child_pid="$1"
	local args="$2"
	local cwd="${3:-}"

	# Method 1: --session flag in process args (chicken-and-egg fallback)
	# After restore, pi is launched as `pi --session <session_id>`.
	# Supports both `--session <id>` and `--session=<id>` forms.
	local sid
	sid=$(echo "$args" | sed -n 's/.*--session[= ] *\([A-Za-z0-9_-]*\).*/\1/p')
	if [ -n "$sid" ]; then
		echo "$sid"
		return
	fi

	# Method 2: session files under ~/.pi/agent/sessions/--<cwd>--.
	# Pi writes one JSONL file per session with a session header. The shared
	# selector keeps the existing process-time scoring and same-cwd dedup policy.
	local sessions_root="${PI_CODING_AGENT_SESSION_DIR:-${HOME}/.pi/agent/sessions}"
	if [ -n "$cwd" ] && [ -d "$sessions_root" ]; then
		local safe_cwd session_dir
		safe_cwd=$(echo "$cwd" | sed -e 's#^[\\/]*##' -e 's#[/\\:]#-#g')
		session_dir="${sessions_root}/--${safe_cwd}--"
		sid=$(select_jsonl_session_id "$child_pid" "$cwd" "$USED_PI_SESSION_IDS" "$session_dir")
		if [ -n "$sid" ]; then
			echo "$sid"
			return
		fi
	fi
}

omp_config_root() {
	echo "${PI_CONFIG_DIR:-${HOME}/.omp}"
}

omp_agent_dir() {
	local profile="$1"
	local config_root
	config_root=$(omp_config_root)
	if [ -n "$profile" ]; then
		echo "${config_root}/profiles/${profile}/agent"
	elif [ -n "${PI_CODING_AGENT_DIR:-}" ]; then
		echo "$PI_CODING_AGENT_DIR"
	else
		echo "${config_root}/agent"
	fi
}

omp_session_root() {
	local profile="$1"
	local xdg_data_home="${XDG_DATA_HOME:-${HOME}/.local/share}"
	local config_root
	config_root=$(omp_config_root)
	if [ -n "$profile" ]; then
		if [ -d "${xdg_data_home}/omp/profiles/${profile}" ]; then
			echo "${xdg_data_home}/omp/profiles/${profile}/sessions"
		else
			echo "${config_root}/profiles/${profile}/agent/sessions"
		fi
	elif [ -d "${xdg_data_home}/omp" ]; then
		echo "${xdg_data_home}/omp/sessions"
	elif [ -n "${PI_CODING_AGENT_DIR:-}" ]; then
		echo "${PI_CODING_AGENT_DIR}/sessions"
	else
		echo "${config_root}/agent/sessions"
	fi
}

omp_terminal_session_root() {
	local profile="$1"
	local xdg_state_home="${XDG_STATE_HOME:-${HOME}/.local/state}"
	if [ -n "$profile" ]; then
		if [ -d "${xdg_state_home}/omp/profiles/${profile}" ]; then
			echo "${xdg_state_home}/omp/profiles/${profile}/terminal-sessions"
		else
			echo "$(omp_agent_dir "$profile")/terminal-sessions"
		fi
	elif [ -d "${xdg_state_home}/omp" ]; then
		echo "${xdg_state_home}/omp/terminal-sessions"
	else
		echo "$(omp_agent_dir "")/terminal-sessions"
	fi
}

omp_terminal_id_from_tty() {
	local pane_tty="$1"
	pane_tty="${pane_tty#/dev/}"
	echo "$pane_tty" | sed -e 's#[/\\:]#-#g'
}

omp_sanitize_path_name() {
	echo "$1" | sed -e 's#[/\\:]#-#g'
}

omp_session_dir_names() {
	local cwd="$1"
	local home="${HOME%/}"
	local tmp="${TMPDIR:-/tmp}"
	tmp="${tmp%/}"
	local primary rel legacy
	case "$cwd" in
	"$home")
		primary="-"
		;;
	"$home"/*)
		rel="${cwd#"$home"/}"
		primary="-$(omp_sanitize_path_name "$rel")"
		;;
	"$tmp")
		primary="-tmp"
		;;
	"$tmp"/*)
		rel="${cwd#"$tmp"/}"
		primary="-tmp-$(omp_sanitize_path_name "$rel")"
		;;
	*)
		primary="--$(echo "$cwd" | sed -e 's#^[\\/]*##' -e 's#[/\\:]#-#g')--"
		;;
	esac
	legacy="--$(echo "$cwd" | sed -e 's#^[\\/]*##' -e 's#[/\\:]#-#g')--"
	echo "$primary"
	[ "$legacy" != "$primary" ] && echo "$legacy"
}

get_omp_breadcrumb_session() {
	local pane_tty="$1"
	local lookup_cwd="$2"
	local profile="$3"
	[ -n "$pane_tty" ] || return 0
	[ -n "$lookup_cwd" ] || return 0

	local terminal_id root breadcrumb recorded_cwd session_file sid
	terminal_id=$(omp_terminal_id_from_tty "$pane_tty")
	[ -n "$terminal_id" ] || return 0
	root=$(omp_terminal_session_root "$profile")
	breadcrumb="${root}/${terminal_id}"
	[ -f "$breadcrumb" ] || return 0

	{
		IFS= read -r recorded_cwd || true
		IFS= read -r session_file || true
	} <"$breadcrumb"
	[ "$recorded_cwd" = "$lookup_cwd" ] || return 0
	[ -f "$session_file" ] || return 0

	sid=$(jsonl_session_id_from_file "$session_file")
	if [ -n "$sid" ]; then
		echo "$sid"
	fi
}

get_omp_session() {
	local child_pid="$1"
	local args="$2"
	local pane_cwd="${3:-}"
	local pane_tty="${4:-}"

	local sid
	# --restore names the session the same way --resume does, and is what a
	# restored pane runs under on an omp that supports it.
	sid=$(_arg_value "$args" --resume -r --session --restore)
	if [ -n "$sid" ]; then
		echo "$sid"
		return
	fi

	local lookup_cwd="$pane_cwd"
	local cwd_arg
	cwd_arg=$(_arg_value "$args" --cwd)
	if [ -n "$cwd_arg" ]; then
		lookup_cwd=$(resolve_path_against "$pane_cwd" "$cwd_arg")
	fi

	local profile
	profile=$(_arg_value "$args" --profile)

	sid=$(get_omp_breadcrumb_session "$pane_tty" "$lookup_cwd" "$profile")
	if [ -n "$sid" ]; then
		echo "$sid"
		return
	fi

	local custom_session_dir
	custom_session_dir=$(_arg_value "$args" --session-dir)
	if [ -n "$custom_session_dir" ]; then
		custom_session_dir=$(resolve_path_against "$lookup_cwd" "$custom_session_dir")
		sid=$(select_jsonl_session_id "$child_pid" "$lookup_cwd" "$USED_OMP_SESSION_IDS" "$custom_session_dir")
		if [ -n "$sid" ]; then
			echo "$sid"
			return
		fi
	fi

	local session_root dir_name
	local -a session_dirs=()
	session_root=$(omp_session_root "$profile")
	while IFS= read -r dir_name; do
		[ -n "$dir_name" ] && session_dirs+=("${session_root}/${dir_name}")
	done < <(omp_session_dir_names "$lookup_cwd")
	sid=$(select_jsonl_session_id "$child_pid" "$lookup_cwd" "$USED_OMP_SESSION_IDS" "${session_dirs[@]}")
	if [ -n "$sid" ]; then
		echo "$sid"
	fi
}

# Resolve grok's active-sessions registry path. grok records every live
# interactive session in ~/.grok/active_sessions.json as an array of
#   { "session_id": "<uuid>", "pid": <int>, "cwd": "<path>", "opened_at": "..." }
# and updates it on session open/close. GROK_HOME replaces the whole ~/.grok
# path; the candidate process's own value wins where /proc exposes it, then
# the hook's environment, then the default (same order as CODEX_HOME).
grok_home() {
	local pid="${1:-}" home=""
	home=$(_process_env_var "$pid" GROK_HOME)
	[ -n "$home" ] || home="${GROK_HOME:-$HOME/.grok}"
	printf '%s\n' "$home"
}

grok_active_sessions_file() {
	printf '%s/active_sessions.json\n' "$(grok_home "${1:-}")"
}

get_grok_session() {
	local child_pid="$1"
	local args="$2"

	# Method 1 (primary): PID lookup in grok's active-sessions registry.
	# Authoritative for every running session regardless of launch form — a
	# bare `grok` (no args) is recorded here with its session_id — and lookup
	# is keyed by PID, so two sessions sharing a cwd never collide (the
	# cwd-scoped ambiguity that opencode/codex/pi fallbacks suffer from does
	# not apply to grok).
	local registry sid
	registry=$(grok_active_sessions_file "$child_pid")
	if [ -f "$registry" ]; then
		sid=$(jq -r --arg pid "$child_pid" \
			'.[]? | select((.pid | tostring) == $pid) | .session_id // empty' \
			"$registry" 2>/dev/null | head -n1 || true)
		if [ -n "$sid" ]; then
			echo "$sid"
			return
		fi
	fi

	# Method 2 (fallback): -r/--resume <uuid> in process args. Covers the
	# chicken-and-egg window right after a restore, before grok has rewritten
	# active_sessions.json. Anchored to a 36-char UUID so a trailing prompt
	# positional can't be mistaken for the ID. Handles `--resume <id>`,
	# `--resume=<id>`, `-r <id>`, and `-r=<id>`.
	sid=$(echo "$args" | sed -n 's/.*--resume[= ] *\([0-9a-fA-F]\{8\}-[0-9a-fA-F-]\{27\}\).*/\1/p')
	[ -z "$sid" ] && sid=$(echo "$args" | sed -n 's/.*-r[= ] *\([0-9a-fA-F]\{8\}-[0-9a-fA-F-]\{27\}\).*/\1/p')
	if [ -n "$sid" ]; then
		echo "$sid"
		return
	fi
}

# --- Rovo CLI ---

# Where the standalone `rovo` CLI persists sessions. Only the default store is
# supported: Rovo's `sessions.persistenceDir` (config.yml) and `--config-file`
# can relocate it, but neither is an environment variable this hook could read
# from the process, so a relocated store is simply not found and the pane is
# skipped (fail closed). `rovo run --config-file` is also rejected by
# detect_tool(). The ACLI extension (`acli rovodev`) uses `~/.rovodev` instead
# and is out of scope.
rovo_sessions_dir() {
	printf '%s\n' "$HOME/.rovo/sessions"
}

# Session UUID from the PID-keyed hook state file, if it is trustworthy.
_rovo_session_from_hook() {
	local pid="$1" file="$STATE_DIR/rovo-$1.json" sid
	[ -f "$file" ] && [ ! -L "$file" ] || return 0
	# A recycled PID could point to another conversation. Require both
	# timestamps, with the same five-second grace as _file_predates_process.
	local file_mtime proc_start
	file_mtime=$(_file_mtime_epoch "$file") || return 0
	proc_start=$(get_process_start_epoch "$pid") || return 0
	[[ "$file_mtime" =~ ^[0-9]+$ && "$proc_start" =~ ^[0-9]+$ ]] || return 0
	[ "$file_mtime" -ge "$((proc_start - 5))" ] || return 0
	sid=$(jq -ser --argjson pid "$pid" '
		select(length == 1) | .[0]
		| select(.tool == "rovo" and .pid == $pid)
		| .session_id | strings
		| select(length == 36 and test("^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$"))
	' "$file" 2>/dev/null) || return 0
	# A native Windows jq ends each line with CRLF.
	printf '%s\n' "${sid%$'\r'}"
}

# Session UUID from an explicit `--restore <uuid>` / `--restore=<uuid>` launch.
# This is what restore itself types, so it covers the window right after a
# tmux restore before any hook has fired for the new PID. A bare `--restore`
# (latest session in cwd) yields nothing: no cwd guessing.
_rovo_session_from_args() {
	local prev="" word
	# In a variable: upstream bash 3.2 cannot parse `(` in an inline =~ regex.
	local uuid_re='^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$'
	set -f
	# shellcheck disable=SC2086  # deliberate word split of flattened ps args
	set -- $1
	set +f
	for word in "$@"; do
		case "$word" in
		--restore=* | --resume=*) word="${word#*=}" ;;
		*)
			case "$prev" in --restore | --resume) ;; *)
				prev="$word"
				continue
				;;
			esac
			;;
		esac
		prev="$word"
		if [[ "$word" =~ $uuid_re ]]; then
			printf '%s\n' "$word"
			return 0
		fi
	done
}

# The hook follows the native session ID as the user changes sessions, so it
# wins. The launch-time --restore argument is only a fallback for a process no
# hook has reported on yet; the newest session in this cwd is never used.
get_rovo_session() {
	local pid="$1" cwd="$2" args="${3:-}" sid dir
	sid=$(_rovo_session_from_hook "$pid")
	[ -n "$sid" ] || sid=$(_rovo_session_from_args "$args")
	[ -n "$sid" ] || return 0
	dir="$(rovo_sessions_dir)/$sid"
	[ -d "$dir" ] && [ ! -L "$dir" ] || return 0
	[ -f "$dir/session_context.json" ] && [ ! -L "$dir/session_context.json" ] && [ -s "$dir/session_context.json" ] || return 0
	[ -f "$dir/metadata.json" ] && [ ! -L "$dir/metadata.json" ] || return 0
	jq -se --arg cwd "$cwd" 'length == 1 and .[0].workspace_path == $cwd' "$dir/metadata.json" >/dev/null 2>&1 || return 0
	printf '%s\n' "$sid"
}

# --- Kiro CLI ---
#
# `kiro-cli` is a launcher. Which descendant owns the session, and where its
# lock lives, depends on the agent engine (verified with kiro-cli 2.22.0):
#
#   v2 (the default UI, also `--tui`):
#     kiro-cli -> kiro-cli-chat chat -> bun tui.js chat -> kiro-cli-chat acp
#     $KIRO_HOME/sessions/cli/<uuid>.lock    {"pid":<acp pid>,"started_at":"..."}
#     $KIRO_HOME/sessions/cli/<uuid>.json    session metadata
#   v3 (`--v3`):
#     kiro-cli -> kiro-cli-chat chat -> bun tui.js chat
#     $KIRO_HOME/sessions/<hash>/sess_<uuid>/.lock          {"pid":<bun pid>,...}
#     $KIRO_HOME/sessions/<hash>/sess_<uuid>/session.json  session metadata
#
# Both engines write the lock and the metadata at startup, and
# `kiro-cli chat --resume-id <id>` rewrites the same lock with the new owner's
# PID. The ID is the file stem for v2 and the directory name (with its `sess_`
# prefix) for v3; kiro-cli routes a `sess_` ID to the v3 engine by itself, so
# restore needs no engine flag. The legacy UI (`--classic` / `--legacy-ui`)
# keeps its conversations in SQLite and writes no lock, so it is not supported.
#
# KIRO_HOME replaces the whole ~/.kiro path; the candidate process's own value
# wins where /proc exposes it, then the hook's environment, then the default
# (same order as GROK_HOME).
kiro_home() {
	local pid="${1:-}" home=""
	home=$(_process_env_var "$pid" KIRO_HOME)
	[ -n "$home" ] || home="${KIRO_HOME:-$HOME/.kiro}"
	printf '%s\n' "$home"
}

# Whether <id> (as `--resume-id` takes it) is a Kiro session restore can resume:
# a well-formed ID whose metadata file exists in <home>.
_kiro_session_resumable() {
	local home="$1" sid="$2" meta
	case "$sid" in
	sess_*)
		_copilot_is_uuid "${sid#sess_}" || return 1
		for meta in "$home"/sessions/*/"$sid"/session.json; do
			[ -f "$meta" ] && return 0
		done
		return 1
		;;
	*)
		_copilot_is_uuid "$sid" || return 1
		[ -f "$home/sessions/cli/$sid.json" ]
		;;
	esac
}

# The candidate PID plus all of its descendants, space-delimited with a leading
# and trailing space so callers can test membership with a glob. The optional
# table argument (a `pid ppid` table) and ASSISTANT_PS_TABLE are test seams;
# production reads one ps snapshot. KIRO_PS_TABLE stays as kiro's own seam.
_process_tree_pids() {
	local root="$1" table="${2:-}"
	[ -n "$table" ] || table="${ASSISTANT_PS_TABLE:-}"
	[ -n "$table" ] || table=$(ps -eo pid= -o ppid= 2>/dev/null)
	printf '%s\n' "$table" | awk -v root="$root" '
		{ pid[NR] = $1; parent[$1] = $2 }
		END {
			seen[root] = 1
			changed = 1
			while (changed) {
				changed = 0
				for (i = 1; i <= NR; i++) {
					p = pid[i]
					if (!(p in seen) && (parent[p] in seen)) { seen[p] = 1; changed = 1 }
				}
			}
			out = " "
			for (p in seen) out = out p " "
			print out
		}'
}

_kiro_process_tree() {
	_process_tree_pids "$1" "${KIRO_PS_TABLE:-}"
}

get_kiro_session_from_lock() {
	local child_pid="$1" home="${2:-}"
	[ -n "$home" ] || home=$(kiro_home "$child_pid")
	[ -d "$home/sessions" ] || return 0

	local tree lock content sid meta lock_pid started
	local best_sid="" best_started=""
	local pid_re='"pid"[[:space:]]*:[[:space:]]*([0-9]+)'
	local started_re='"started_at"[[:space:]]*:[[:space:]]*"([^"]*)"'
	tree=$(_kiro_process_tree "$child_pid")
	# v2 locks, then v3 locks. The v3 glob needs the `sess_` directory, so the
	# per-workspace `.index/.lock` never matches.
	for lock in "$home"/sessions/cli/*.lock "$home"/sessions/*/sess_*/.lock; do
		[ -f "$lock" ] || continue
		case "$lock" in
		*/.lock)
			sid="${lock%/.lock}"
			sid="${sid##*/}"
			_copilot_is_uuid "${sid#sess_}" || continue
			meta="${lock%/.lock}/session.json"
			;;
		*)
			sid="${lock##*/}"
			sid="${sid%.lock}"
			_copilot_is_uuid "$sid" || continue
			meta="${lock%.lock}.json"
			;;
		esac
		content=""
		IFS= read -r content <"$lock" 2>/dev/null || [ -n "$content" ] || continue
		[[ "$content" =~ $pid_re ]] || continue
		lock_pid="${BASH_REMATCH[1]}"
		# Only locks owned by this pane's process tree. Kiro leaves locks of
		# killed sessions behind, so ownership by a live descendant is the gate.
		case "$tree" in *" $lock_pid "*) ;; *) continue ;; esac
		# Resumability gate: restore needs the session metadata file.
		[ -f "$meta" ] || continue
		# A recycled PID would otherwise adopt a dead session's stale lock.
		_file_predates_process "$lock" "$lock_pid" && continue
		started=""
		[[ "$content" =~ $started_re ]] && started="${BASH_REMATCH[1]}"
		# Several owned locks (an in-TUI session switch) -> newest start wins.
		# started_at is RFC 3339 UTC, so string order is time order.
		if [ -z "$best_sid" ] || [[ "$started" > "$best_started" ]]; then
			best_sid="$sid"
			best_started="$started"
		fi
	done
	[ -n "$best_sid" ] && echo "$best_sid"
	return 0
}

get_kiro_session() {
	local child_pid="$1"
	local args="$2"
	local home sid=""
	home=$(kiro_home "$child_pid")

	# Primary: lock owned by the pane's process tree. Keyed by PID, so two
	# sessions in one cwd never collide and a bare `kiro-cli` is covered.
	sid=$(get_kiro_session_from_lock "$child_pid" "$home")
	if [ -n "$sid" ]; then
		echo "$sid"
		return 0
	fi

	# Fallback: --resume-id <id> in argv, for the window right after a restore
	# before the session owner has taken its lock.
	local hex='[0-9a-fA-F]'
	local id_re="--resume-id[= ]+((sess_)?${hex}{8}-${hex}{4}-${hex}{4}-${hex}{4}-${hex}{12})"
	if [[ "$args" =~ $id_re ]]; then
		sid="${BASH_REMATCH[1]}"
		_kiro_session_resumable "$home" "$sid" && echo "$sid"
	fi
	return 0
}

# --- Mistral Vibe CLI ---
#
# `vibe` (the uv shim) execs `vibe-rs`, which spawns `vibe-app-server`; the
# pane's tree always contains the launcher, so detection matches vibe/vibe-rs.
# Sessions live under $VIBE_HOME/logs/session (VIBE_HOME default ~/.vibe;
# the VIBE_SESSION_LOGGING_SAVE_DIR env relocates the whole directory; the
# equivalent session_logging.save_dir in config.toml is not read here). Every running session takes a PID-keyed
# lease at logs/session/active/<uuid>.lock.json:
#   {"acquired_at":"...","lease_version":1,"process_id":<pid>,"session_id":"<uuid>"}
# where process_id is the vibe-app-server PID, a child of vibe-rs (verified
# with vibe 3.2.1: every running launcher, bare/`--continue`/`--resume` alike,
# holds exactly one). The lease is the primary PID -> session mapping; payloads
# are unified/<uuid>/ (current) or legacy session_<ts>_<hex>/ (older, whose
# dir-name suffix is the UUID's first segment), each with a meta.json.
# `--resume <id>` in argv is the fallback; it accepts the full UUID or its
# 8-hex prefix, so a prefix is expanded against the session dirs.
vibe_home() {
	local pid="${1:-}" home=""
	home=$(_process_env_var "$pid" VIBE_HOME)
	[ -n "$home" ] || home="${VIBE_HOME:-$HOME/.vibe}"
	printf '%s\n' "$home"
}

vibe_session_dir() {
	local pid="${1:-}" dir=""
	dir=$(_process_env_var "$pid" VIBE_SESSION_LOGGING_SAVE_DIR)
	[ -n "$dir" ] || dir="${VIBE_SESSION_LOGGING_SAVE_DIR:-}"
	[ -n "$dir" ] || dir="$(vibe_home "$pid")/logs/session"
	printf '%s\n' "$dir"
}

# Does a session payload for <sid> (full UUID or 8-hex prefix) still exist?
# Restore resumes by ID, so a lease pointing at a deleted session must not win.
# A full UUID needs its own payload: unified/<uuid>/, or a legacy
# session_<ts>_<prefix>/ whose meta.json names that exact UUID. A different
# session that merely shares the 8-hex prefix does not count. Only a bare
# 8-hex ID (which vibe itself resolves by prefix) is matched by prefix.
_vibe_session_dir_exists() {
	local session_dir="$1" sid="$2" d meta_sid
	local prefix="${sid%%-*}"
	case "$sid" in
	????????-????-????-????-????????????)
		[ -d "$session_dir/unified/$sid" ] && return 0
		for d in "$session_dir"/session_*"_$prefix"; do
			[ -f "$d/meta.json" ] || continue
			meta_sid=$(jq -r '.session_id // empty' "$d/meta.json" 2>/dev/null || true)
			meta_sid="${meta_sid%$'\r'}"
			[ "$meta_sid" = "$sid" ] && return 0
		done
		return 1
		;;
	esac
	for d in "$session_dir"/unified/"$prefix"-* "$session_dir"/session_*"_$prefix"; do
		[ -d "$d" ] && return 0
	done
	return 1
}

# Expand an 8-hex resume prefix to the full UUID using the session dirs.
_vibe_resolve_full_id() {
	local session_dir="$1" id="$2" d full
	case "$id" in
	????????-????-????-????-????????????) echo "$id"; return 0 ;;
	esac
	for d in "$session_dir"/unified/"$id"-*; do
		[ -d "$d" ] || continue
		full="${d##*/}"
		case "$full" in
		"$id"-????-????-????-????????????) echo "$full"; return 0 ;;
		esac
	done
	for d in "$session_dir"/session_*"_$id"; do
		[ -d "$d" ] || continue
		full=$(jq -r '.session_id // empty' "$d/meta.json" 2>/dev/null || true)
		full="${full%$'\r'}"
		[ -n "$full" ] && { echo "$full"; return 0; }
	done
	# Unknown layout: keep the prefix as-is rather than drop the session.
	echo "$id"
	return 0
}

# `<process_id>\t<session_id>` for one well-formed lease, parsed with jq so the
# lease's formatting (single-line or pretty-printed) does not matter. Each
# lease is parsed on its own, so a truncated or malformed one is skipped
# without hiding the others, and the caller keeps the file name from its own
# glob rather than jq's input_filename (a native Windows jq reports a
# converted path there, and @tsv would double its backslashes).
_vibe_read_lease() {
	jq -r 'select(type == "object" and (.process_id | type) == "number" and (.session_id | type) == "string") | [(.process_id | tostring), .session_id] | @tsv' "$1" 2>/dev/null || true
}

get_vibe_session_from_lock() {
	local child_pid="$1"
	local session_dir="${2:-}"
	[ -n "$session_dir" ] || session_dir=$(vibe_session_dir "$child_pid")
	[ -d "$session_dir/active" ] || return 0

	local tree lock lock_pid sid key owned=0
	local best_sid="" best_key=""
	local -a locks=()
	for lock in "$session_dir"/active/*.lock.json; do
		[ -f "$lock" ] && locks+=("$lock")
	done
	[ "${#locks[@]}" -gt 0 ] || return 0
	tree=$(_process_tree_pids "$child_pid")
	for lock in "${locks[@]}"; do
		while IFS=$'\t' read -r lock_pid sid; do
			# A native Windows jq ends each line with CRLF.
			sid="${sid%$'\r'}"
			[ -n "$lock_pid" ] || continue
			case "$sid" in
			????????-????-????-????-????????????) ;;
			????????)
				case "$sid" in
				*[!0-9a-fA-F]*) continue ;;
				esac
				;;
			*) continue ;;
			esac
			# Only leases owned by this pane's process tree: a SIGKILLed vibe
			# leaves its lease behind, and an unrelated pane must not adopt it.
			case "$tree" in *" $lock_pid "*) ;; *) continue ;; esac
			# A recycled PID would otherwise adopt a dead session's stale lease.
			_file_predates_process "$lock" "$lock_pid" && continue
			# This process holds a live lease, so it is a lease-era vibe even if
			# the payload check below rejects the session.
			owned=1
			# Resumability gate: the session payload must still exist.
			_vibe_session_dir_exists "$session_dir" "$sid" || continue
			# Several owned leases (an in-TUI session switch) -> newest wins.
			key=$(_file_recency_key "$lock")
			[ -n "$key" ] || continue
			if [ -z "$best_sid" ] || [[ "$key" > "$best_key" ]]; then
				best_key="$key"
				best_sid="$sid"
			fi
		done < <(_vibe_read_lease "$lock")
	done
	if [ -n "$best_sid" ]; then
		echo "$best_sid"
		return 0
	fi
	# 3: the tree owns a live lease but no resumable session (its payload is
	# not written yet, or was deleted). The caller must not guess by cwd.
	[ "$owned" -eq 0 ] || return 3
	return 0
}

# Is this a headless `vibe -p/--prompt/--prompt-file` run? Those are one-shot
# jobs, never a session to resume interactively. Walks the flattened argv after
# the vibe/vibe-rs token and stops at the first positional (the interactive
# INITIAL_PROMPT), so prompt text that happens to contain `-p` is not mistaken
# for the flag. Values of known value-taking options are skipped.
_vibe_is_headless() {
	local args="$1" tok reglob="" started=0 skip_next=0
	local value_flags=" ${OPTION_VALUE_FLAGS_FALLBACK_vibe:-} "
	case "$-" in *f*) ;; *) reglob=1 ;; esac
	set -f
	# shellcheck disable=SC2086 # deliberate tokenization of flattened ps argv
	set -- $args
	[ -n "$reglob" ] && set +f
	for tok in "$@"; do
		if [ "$started" -eq 0 ]; then
			case "${tok##*/}" in vibe | vibe-rs) started=1 ;; esac
			continue
		fi
		# Skip an option's value, unless it is itself a flag: --resume takes
		# an optional value, so `--resume -p ...` is the picker plus -p.
		if [ "$skip_next" -eq 1 ]; then
			skip_next=0
			case "$tok" in -*) ;; *) continue ;; esac
		fi
		case "$tok" in
		-p | --prompt | --prompt=* | --prompt-file | --prompt-file=* | -p?*) return 0 ;;
		--) return 1 ;;
		--*=*) ;;
		-*)
			case "$value_flags" in *" $tok "*) skip_next=1 ;; esac
			;;
		*) return 1 ;;
		esac
	done
	return 1
}

get_vibe_session() {
	local child_pid="$1"
	local args="$2"
	local pane_cwd="${3:-}"
	# The cwd-scoped meta.json guess can misidentify a live session, so the
	# batched resolver only allows it in pass 2 (after every candidate's
	# PID-specific state was tried). Standalone callers keep it, as for claude.
	local allow_deferred_fallback="${4:-1}"
	local session_dir sid="" lease_rc=0

	# Headless runs are not resumable sessions. Checked first: a lease or a
	# cwd match would otherwise turn a one-shot `vibe -p` into an interactive
	# resume of some session on restore.
	_vibe_is_headless "$args" && return 0

	session_dir=$(vibe_session_dir "$child_pid")

	# Primary: the PID-keyed active lease. Keyed by PID, so two sessions in
	# one cwd never collide and a bare `vibe` is covered.
	sid=$(get_vibe_session_from_lock "$child_pid" "$session_dir") || lease_rc=$?
	if [ -n "$sid" ]; then
		echo "$sid"
		return 0
	fi

	# Fallback 1: --resume <id> / --resume=<id> in argv, for the window right
	# after a restore before the app-server has taken its lease. The picker
	# form `--resume` with no value carries no ID. Anchored to hex so a
	# trailing positional prompt cannot be mistaken for the ID.
	local id_re='--resume[= ]+([0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|[0-9a-fA-F]{8})'
	if [[ "$args" =~ $id_re ]]; then
		sid="${BASH_REMATCH[1]}"
		sid=$(_vibe_resolve_full_id "$session_dir" "$sid")
		# A full UUID must still have its payload, the same gate the lease
		# path applies: otherwise a session deleted while its pane kept
		# running is saved and restore tries to resume it. An unexpanded
		# 8-hex prefix (unknown layout) is kept rather than dropped.
		case "$sid" in
		????????-????-????-????-????????????)
			_vibe_session_dir_exists "$session_dir" "$sid" || return 0
			;;
		esac
		[ -n "$sid" ] && echo "$sid"
		return 0
	fi

	# Fallback 2 (deferred to resolver pass 2, cwd-scoped): newest session
	# whose meta.json working_directory matches the pane cwd. Only for vibe
	# versions that predate the active leases: a process that holds a live
	# lease (lease_rc 3) has a session of its own, just not a resumable one
	# yet, and the newest session in its cwd is some other conversation.
	[ "$allow_deferred_fallback" = "1" ] || return 0
	[ "$lease_rc" -ne 3 ] || return 0
	if [ -n "$pane_cwd" ] && [ -d "$session_dir" ]; then
		local meta best_sid="" best_mtime="" mtime meta_sid meta_cwd
		for meta in "$session_dir"/unified/*/meta.json "$session_dir"/session_*/meta.json; do
			[ -f "$meta" ] || continue
			meta_sid=""
			meta_cwd=""
			IFS=$'\t' read -r meta_sid meta_cwd < <(jq -r '[.session_id // empty, .environment.working_directory // empty] | @tsv' "$meta" 2>/dev/null || true)
			# A native Windows jq ends the line with CRLF.
			meta_cwd="${meta_cwd%$'\r'}"
			[ "$meta_cwd" = "$pane_cwd" ] || continue
			[ -n "$meta_sid" ] || continue
			mtime=$(_file_mtime_epoch "$meta")
			[ -n "$mtime" ] || continue
			if [ -z "$best_sid" ] || [ "$mtime" -gt "$best_mtime" ]; then
				best_mtime="$mtime"
				best_sid="$meta_sid"
			fi
		done
		[ -n "$best_sid" ] && echo "$best_sid"
	fi
	return 0
}

# agy keeps the selected conversation in its own process log, including
# in-TUI switches. Never select the newest conversation by working directory.
get_agy_session() {
	python3 "$PY_DIR/agy_session.py" "$1" "$2" "${3:-}"
}

register_codex_session_id() {
	local sid="$1"
	[ -z "$sid" ] && return
	case "$USED_CODEX_SESSION_IDS"$'\t' in
	*$'\t'"$sid"$'\t'*) ;;
	*)
		USED_CODEX_SESSION_IDS="${USED_CODEX_SESSION_IDS}"$'\t'"$sid"
		;;
	esac
}

register_claude_session_id() {
	local sid="$1"
	[ -z "$sid" ] && return
	case "$USED_CLAUDE_SESSION_IDS"$'\t' in
	*$'\t'"$sid"$'\t'*) ;;
	*)
		USED_CLAUDE_SESSION_IDS="${USED_CLAUDE_SESSION_IDS}"$'\t'"$sid"
		;;
	esac
}

reserve_claude_session_id() {
	local sid="$1"
	[ -z "$sid" ] && return
	case "$RESERVED_CLAUDE_SESSION_IDS"$'\t' in
	*$'\t'"$sid"$'\t'*) ;;
	*)
		RESERVED_CLAUDE_SESSION_IDS="${RESERVED_CLAUDE_SESSION_IDS}"$'\t'"$sid"
		;;
	esac
}

# Reserve Claude IDs that have an exact owner before any pane may use the
# ambiguous cwd fallback. The batch cache is the fast path. On jq < 1.7 it is
# absent, and a corrupt input can leave it partial, so read only the state files
# whose PIDs were not represented there. This keeps the normal one-jq hot path
# while making the correctness fallback independent of jq version/schema luck.
reserve_claude_candidate_sessions() {
	local matches="$1" us="$2" state_cache_file="$3"
	local cached_pids="" pid sid model env state_file base args tool

	if [ -s "$state_cache_file" ]; then
		while IFS="$us" read -r pid sid model env; do
			case "$pid" in
			'' | *[!0-9]*) continue ;;
			esac
			[ -f "$STATE_DIR/claude-${pid}.json" ] || continue
			reserve_claude_session_id "$sid"
			cached_pids="${cached_pids}"$'\t'"$pid"
		done <"$state_cache_file"
	fi

	for state_file in "$STATE_DIR"/claude-*.json; do
		[ -f "$state_file" ] || continue
		base="${state_file##*/}"
		pid="${base#claude-}"
		pid="${pid%.json}"
		case "$pid" in
		'' | *[!0-9]*) continue ;;
		esac
		case "$cached_pids"$'\t' in
		*$'\t'"$pid"$'\t'*) continue ;;
		esac
		sid=$(jq -r '.session_id // empty' "$state_file" 2>/dev/null || true)
		reserve_claude_session_id "$sid"
	done

	while IFS=$'\t' read -r _target tool pid args _cwd _tty _sess _win _idx; do
		[ "$tool" = "claude" ] || continue
		sid=$(_arg_value "$args" --resume)
		[ -n "$sid" ] || sid=$(_arg_value "$args" --session-id)
		reserve_claude_session_id "$sid"
	done < <(printf '%s\n' "$matches")
}

register_pi_session_id() {
	local sid="$1"
	[ -z "$sid" ] && return
	case "$USED_PI_SESSION_IDS"$'\t' in
	*$'\t'"$sid"$'\t'*) ;;
	*)
		USED_PI_SESSION_IDS="${USED_PI_SESSION_IDS}"$'\t'"$sid"
		;;
	esac
}

register_omp_session_id() {
	local sid="$1"
	[ -z "$sid" ] && return
	case "$USED_OMP_SESSION_IDS"$'\t' in
	*$'\t'"$sid"$'\t'*) ;;
	*)
		USED_OMP_SESSION_IDS="${USED_OMP_SESSION_IDS}"$'\t'"$sid"
		;;
	esac
}

# Wall-clock start time of a process, as a Unix epoch (seconds). Prints nothing
# when it can't be determined. Session matching uses this to tell the live
# assistant session apart from stale sessions sharing the same cwd; without it,
# matching degrades to "newest session in this cwd" and can restore the wrong one.
#
# Linux reads /proc/PID/stat directly with the shell's `read` builtin — no
# fork/exec, matching read_process_env() and ~30x cheaper than spawning ps.
# macOS/BSD have no /proc, so fall back to elapsed time (`ps -o etime=`) there.
# (The old `ps -o etimes=` used everywhere was a GNU keyword BSD ps rejects, so
# it silently produced nothing on macOS — see issue #49.)
get_process_start_epoch() {
	local pid="$1"
	[ -n "$pid" ] || return 0

	local stat_file="/proc/${pid}/stat"
	if [ -r "$stat_file" ]; then
		local stat_line
		IFS= read -r stat_line <"$stat_file" 2>/dev/null || return 0
		# comm (field 2) is parenthesized and may contain spaces or ')', so
		# slice past the final ')'. What remains starts at state (field 3);
		# starttime (field 22, clock ticks since boot) is then index 19.
		local rest="${stat_line##*)}"
		local -a fields
		# shellcheck disable=SC2206  # deliberate word-split on numeric fields
		fields=($rest)
		local starttime="${fields[19]}"
		case "$starttime" in
		'' | *[!0-9]*) return 0 ;;
		esac

		# Boot time (epoch) from /proc/stat; clock ticks/sec from getconf.
		local btime="" line
		while IFS= read -r line; do
			case "$line" in
			'btime '*)
				btime="${line#btime }"
				break
				;;
			esac
		done </proc/stat
		case "$btime" in
		'' | *[!0-9]*) return 0 ;;
		esac

		local hz
		hz=$(getconf CLK_TCK 2>/dev/null)
		case "$hz" in
		'' | *[!0-9]*) hz=100 ;;
		esac

		echo "$((btime + starttime / hz))"
		return 0
	fi

	# Non-Linux (macOS/BSD): no /proc. Derive the start from *elapsed* time
	# (`ps -o etime=`) rather than an absolute wall-clock timestamp. Elapsed time
	# is a plain duration, so — unlike parsing `ps -o lstart=` — it carries no
	# timezone, DST-repeated-hour, or locale ambiguity. Absolute /bin paths so a
	# PATH with Homebrew coreutils ahead of /bin can't shadow the system ps/date
	# with GNU builds (see issue #49 review).
	local etime seconds
	etime=$(/bin/ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ') || return 0
	seconds=$(_etime_to_seconds "$etime")
	[ -n "$seconds" ] || return 0
	echo "$(($(/bin/date +%s) - seconds))"
}

# Convert a BSD `ps -o etime=` elapsed time ("[[dd-]hh:]mm:ss") to whole seconds,
# or print nothing if it doesn't match. Pure arithmetic — no date binary, locale,
# or timezone involved. Split out so the day-component cases (with and without the
# leading "dd-") are unit testable without a live process (see issue #49).
_etime_to_seconds() {
	local etime="$1" days=0 rest
	[ -n "$etime" ] || return 0
	# Optional leading "dd-" day count.
	case "$etime" in
	*-*)
		days=${etime%%-*}
		rest=${etime#*-}
		;;
	*)
		rest=$etime
		;;
	esac
	# rest is [hh:]mm:ss — split on ':'. Feed it through a process substitution
	# (concurrent reader) rather than a `<<<` here-string: on bash >= 5.1 a
	# here-string is written to a pipe before its reader runs and can block on
	# macOS under pipe-memory pressure — the same failure mode as issue #48.
	local -a parts
	IFS=: read -r -a parts < <(printf '%s' "$rest")
	local hours mins secs
	case "${#parts[@]}" in
	3) hours=${parts[0]} mins=${parts[1]} secs=${parts[2]} ;;
	2) hours=0 mins=${parts[0]} secs=${parts[1]} ;;
	*) return 0 ;;
	esac
	# Every component must be a non-empty run of digits.
	local part
	for part in "$days" "$hours" "$mins" "$secs"; do
		case "$part" in
		'' | *[!0-9]*) return 0 ;;
		esac
	done
	# 10# forces base-10 so zero-padded fields (e.g. "08") aren't read as octal.
	echo "$((10#$days * 86400 + 10#$hours * 3600 + 10#$mins * 60 + 10#$secs))"
}

# Merge one advisory relaunch candidate into the user-visible ledger. Process
# lifetime is only a ranking hint: it never participates in voucher matching or
# restore authorization. Entries unseen for 30 days are pruned and the 200 most
# recently observed entries are retained.
relaunch_ledger_apply() {
	local tool="$1" canon="$2" pid="$3"
	local now_epoch now_iso start_epoch lifetime=0 cutoff existing tmp
	now_epoch=$(date +%s)
	now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	start_epoch=$(get_process_start_epoch "$pid")
	case "$start_epoch" in
	'' | *[!0-9]*) ;;
	*)
		if [ "$start_epoch" -le "$now_epoch" ]; then
			lifetime=$((now_epoch - start_epoch))
		fi
		;;
	esac
	cutoff=$((now_epoch - 30 * 24 * 60 * 60))

	# The existing ledger reaches jq on stdin, never as an argument: at the
	# 200-entry cap it exceeds the argv limit on Git Bash ("Argument list too
	# long"), and the retention logic silently stops applying. A missing or
	# unreadable file reads as empty, which the program decodes as [].
	existing=/dev/null
	[ -f "$RELAUNCH_LEDGER_FILE" ] && existing="$RELAUNCH_LEDGER_FILE"
	tmp=$(mktemp "${RELAUNCH_LEDGER_FILE}.tmp.XXXXXX") || return 1
	RELAUNCH_LEDGER_TMP="$tmp"
	if ! (umask 077 && jq -Rs \
		--arg tool "$tool" \
		--arg cmd "$canon" \
		--arg now_iso "$now_iso" \
		--argjson now "$now_epoch" \
		--argjson cutoff "$cutoff" \
		--argjson lifetime "$lifetime" '
		(. | try fromjson catch []) as $decoded |
		(if ($decoded | type) == "array" then $decoded else [] end) as $entries |
		($entries | map(select((.last_seen_epoch // 0) >= $cutoff))) as $fresh |
		($fresh | map(select(.tool == $tool and .cmd == $cmd)) | first // {}) as $prior |
		($fresh
		 | map(select(.tool != $tool or .cmd != $cmd))
		 | . + [{
			tool: $tool,
			cmd: $cmd,
			seen: (($prior.seen // 0) + 1),
			longest_seconds: ([($prior.longest_seconds // 0), $lifetime] | max),
			first_seen: ($prior.first_seen // $now_iso),
			last_seen: $now_iso,
			last_seen_epoch: $now
		  }]
		 | sort_by(.last_seen_epoch) | reverse | .[:200])
	' <"$existing" >"$tmp"); then
		rm -f "$tmp"
		RELAUNCH_LEDGER_TMP=""
		return 1
	fi
	mv -f "$tmp" "$RELAUNCH_LEDGER_FILE"
	RELAUNCH_LEDGER_TMP=""
}

# Handle the shared no-session-ID path used by both the batched resolver and
# legacy emit_session(). Shape only controls whether the command is proposed in
# the ledger. A hand-written exact voucher can authorize a shape-rejected line;
# conversely, a shape-ok line is never authorization by itself.
handle_sessionless_relaunch() {
	local target="$1" tool="$2" pid="$3" raw_args="$4" cwd="$5"
	local log_missing="${6:-1}"
	local prefix
	prefix="detected $tool in $target (pid $pid) but no session ID available $(missing_session_hint "$tool" "$pid")"
	local canon="" canon_log="" vouched_line="" shape_ok=0 relaunch_parts

	case "$RELAUNCH_ENABLED" in
	on | yes | true | 1) ;;
	*)
		[ "$log_missing" = "1" ] && log "$prefix: relaunch disabled"
		return 1
		;;
	esac

	canon=$(relaunch_canon "$tool" "$raw_args") || {
		[ "$log_missing" = "1" ] && log "$prefix: relaunch argv could not be canonicalized"
		return 1
	}
	# Every diagnostic below quotes the canonical command. A pane launched with
	# an inline key is exactly the case that lands here -- relaunch_shape_ok()
	# rejects credential flags, so the rejection message would otherwise be the
	# one place the key is written to assistant-save.log verbatim. Log the
	# stripped form; $canon itself stays intact for the shape and ledger checks,
	# which must see the real argv.
	canon_log=$(strip_credential_flags "$canon" "$tool relaunch cmd")

	if relaunch_shape_ok "$canon"; then
		shape_ok=1
		if ! relaunch_ledger_apply "$tool" "$canon" "$pid"; then
			log "warning: failed to update relaunch candidates ledger for $canon_log"
		fi
	fi

	vouched_line=$(relaunch_voucher_match "$tool" "$canon") || {
		if [ "$log_missing" = "1" ]; then
			if [ "$shape_ok" -eq 1 ]; then
				log "$prefix: relaunch cmd not vouched: $canon_log"
			else
				log "$prefix: relaunch shape rejected: $canon_log"
			fi
		fi
		return 1
	}

	relaunch_parts="${RELAUNCH_PARTS_FILE:-}"
	if [ -z "$relaunch_parts" ] && [ -n "${PARTS_FILE:-}" ]; then
		relaunch_parts="${PARTS_FILE}.relaunch"
		RELAUNCH_PARTS_FILE="$relaunch_parts"
	fi
	if [ -z "$relaunch_parts" ]; then
		log "warning: no relaunch parts file available for $canon_log"
		return 1
	fi

	# Five fields by design: keep the established session TSV schema untouched.
	tsv_row "$target" "$tool" "$cwd" "$pid" "$vouched_line" >>"$relaunch_parts"
	[ "$log_missing" = "1" ] && log "$prefix: relaunch vouched: $vouched_line"
	return 0
}

# Read user-configured variables directly from a detected assistant process.
# Claude and OpenCode normally provide these through their session hooks, but
# tools without hooks (including Codex) need save-time process inspection.
#
# Linux exposes the environment as NUL-delimited records in /proc. Other
# platforms retain the existing hook-only behavior by returning null.
read_process_env() {
	local pid="$1"
	local environ_file="/proc/${pid}/environ"

	if [ -z "$CAPTURE_ENV" ]; then
		echo "null"
		return
	fi

	# Open first so a process exiting between detection and inspection cannot
	# turn the best-effort capture into a fatal redirection error.
	if ! { exec 3<"$environ_file"; } 2>/dev/null; then
		echo "null"
		return
	fi

	local env_json="{}" entry name value
	while IFS= read -r -d '' entry; do
		name="${entry%%=*}"
		[ "$name" != "$entry" ] || continue
		[[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
		case " $CAPTURE_ENV " in
		*" $name "*)
			value="${entry#*=}"
			# Feed the accumulator through a pipe (concurrent reader) rather
			# than a here-string: a `<<<` write happens before jq is exec'd and
			# can block if the pipe buffer cannot grow (see PY_DIR note above).
			env_json=$(printf '%s' "$env_json" | jq -c --arg key "$name" --arg value "$value" \
				'. + {($key): $value}')
			;;
		esac
	done <&3
	exec 3<&-

	if [ "$env_json" = "{}" ]; then
		echo "null"
	else
		echo "$env_json"
	fi
}

# Merge save-time process variables over hook-captured values. The running
# process is authoritative for variables explicitly requested by the user.
merge_process_env() {
	local pid="$1"
	local saved_env="${2:-null}"
	local process_env
	process_env=$(read_process_env "$pid")
	if [ -z "$process_env" ] || [ "$process_env" = "null" ]; then
		echo "${saved_env:-null}"
		return
	fi

	jq -nc \
		--argjson saved "${saved_env:-null}" \
		--argjson process "$process_env" \
		'($saved // {}) + $process'
}

# Model fallback when the state file carries none: the first `--model <value>`
# or `--model=<value>` in the process args. One definition for both producers
# (the batched resolver and the compatibility emit_session), which had drifted
# into a bash regex and a sed expression that disagreed on repeated flags.
# Regex kept in a variable for bash 3.2, where an inline group fails to parse.
model_from_args() {
	local args="$1" re='--model[= ]([^ ]+)'
	if [[ "$args" =~ $re ]]; then
		printf '%s\n' "${BASH_REMATCH[1]}"
	fi
	return 0
}

# --- CLI args extraction helpers ---

# Exact argv, boundaries intact, from /proc/<pid>/cmdline (NUL-separated).
# `ps` flattens argv and destroys the quoting, which makes a single value
# containing spaces indistinguishable from several values -- and for Copilot's
# variadic permission options (`--deny-tool 'shell(git push)'` vs `--deny-tool a
# b`) guessing wrong silently changes what the agent is allowed to do. Linux and
# WSL do not have to guess. macOS has no equivalent readable interface, so it
# falls back to the heuristic below and errs toward dropping.
#
# Claude has the same ambiguity for a different reason: it *does* take a
# positional prompt, so a flattened `--model opus my prompt` could be a quoted
# model or a model plus a prompt, and the value of a `*-file` option is a path
# that a space splits into a fragment.
#
# Emits the arguments after the binary (and after a node launcher's script path),
# NUL-delimited so embedded newlines remain part of their original argv element.
# Prints nothing when /proc is unavailable.
_exact_argv() {
	local pid="$1" tool="$2"
	[ -n "$pid" ] || return 0
	local cmdline="/proc/${pid}/cmdline"
	[ -r "$cmdline" ] || return 0

	local tok i=0
	# Bash cannot store NUL, but `read -d ''` treats it as the delimiter while
	# preserving every other byte in the argv element. Converting NUL to newline
	# would split a legal embedded newline into a fabricated argument; if that
	# fragment started with `--dangerously-skip-permissions`, restore could replay
	# a flag the user never passed.
	while IFS= read -r -d '' tok; do
		i=$((i + 1))
		# Skip argv[0], and a second token that is the script path of a node
		# launcher -- mirrors the prefix stripping extract_cli_args does.
		if [ "$i" -eq 1 ]; then continue; fi
		if [ "$i" -eq 2 ]; then
			case "$tok" in
			*/"$tool") continue ;;
			esac
		fi
		printf '%s\0' "$tok"
	done <"$cmdline" 2>/dev/null
	return 0
}

# Options that *restrict* the agent: a denial, an exclusion, or a whitelist that
# implies everything else is off. Losing one of these makes the restored session
# more powerful than the user asked for, so ambiguity must not preserve a guess
# and no other replay flag can safely survive alongside it.
#
# Deliberately excludes the granting options (--allow-*, --add-dir): dropping a
# grant only ever narrows what the agent can do, which is the safe direction.
_copilot_is_restriction_flag() {
	case "$1" in
	--deny-* | --available-tools | --excluded-tools) return 0 ;;
	esac
	return 1
}

# Claude options whose loss can broaden the restored session. A deny list and
# --tools are direct restrictions; --setting-sources can suppress project-local
# configuration, while an explicit --settings document can itself carry policy.
_claude_is_restriction_flag() {
	case "$1" in
	--disallowedTools | --disallowed-tools | --tools | --setting-sources | --settings | --permission-mode) return 0 ;;
	esac
	return 1
}

# Rebuild cli_args from exact argv, dropping any value that cannot survive the
# whitespace-joined `cli_args` field along with the option it belongs to.
_copilot_args_from_exact_argv() {
	local pid="$1"
	local -a argv=() out=()
	local tok dropped_permission=0
	while IFS= read -r -d '' tok; do
		argv[${#argv[@]}]="$tok"
	done < <(
		if replay_has_exclusions copilot flags; then
			_exact_argv "$pid" copilot | replay_filter_exact_argv copilot
		else
			_exact_argv "$pid" copilot
		fi
	)
	[ "${#argv[@]}" -gt 0 ] || return 1

	local i last
	for ((i = 0; i < ${#argv[@]}; i++)); do
		tok="${argv[$i]}"
		case "$tok" in
		*[[:space:]]*)
			# Unrepresentable once joined by spaces. An equals-form option is
			# self-contained, so drop that token itself; a separate value drops
			# the preceding option. In both forms, report a lost restriction.
			case "$tok" in
			-*=*)
				_copilot_is_restriction_flag "${tok%%=*}" && dropped_permission=1
				;;
			*)
				if [ "${#out[@]}" -gt 0 ]; then
					last="${out[$((${#out[@]} - 1))]}"
					case "$last" in
					-*)
						_copilot_is_restriction_flag "${last%%=*}" && dropped_permission=1
						unset "out[$((${#out[@]} - 1))]"
						out=(${out[@]+"${out[@]}"})
						;;
					esac
				fi
				;;
			esac
			;;
		*) out[${#out[@]}]="$tok" ;;
		esac
	done
	[ "${#out[@]}" -gt 0 ] && printf '%s' "${out[*]}"
	# These helpers run inside $(), where a variable assignment would be
	# discarded, so the permission drop is reported through the exit status.
	[ "$dropped_permission" -eq 1 ] && return 9
	return 0
}

# Rebuild Claude's replay args from exact argv, settling two questions the
# flattened form can only guess at.
#
# A value containing whitespace cannot survive `cli_args`, which restore
# word-splits back apart, so the option is dropped rather than replayed as a
# fragment. That matters most for --system-prompt-file and
# --append-system-prompt-file: Claude exits with "Append system prompt file not
# found: <fragment>" and the pane never resumes, whereas dropping the option
# only costs the extra system prompt.
#
# And the first genuine positional is unambiguous here, so the prompt and its
# tail are dropped without taking a following option with them -- flattening is
# what forced that tail rule to be so blunt, since a prompt's own words are
# indistinguishable from further values.
#
# Returns 1 when exact argv is unavailable (no /proc), leaving the caller on the
# flattened path.
_claude_args_from_exact_argv() {
	local pid="$1"
	local -a argv=() out=()
	local tok flag next dropped_restriction=0
	while IFS= read -r -d '' tok; do
		argv[${#argv[@]}]="$tok"
	done < <(
		if replay_has_exclusions claude flags; then
			_exact_argv "$pid" claude | replay_filter_exact_argv claude
		else
			_exact_argv "$pid" claude
		fi
	)
	[ "${#argv[@]}" -gt 0 ] || return 1

	local value_flags variadic_flags
	value_flags=" $(_discover_option_value_flags claude) "
	variadic_flags=" $(_claude_variadic_flags) "

	local i n=${#argv[@]}
	for ((i = 0; i < n; i++)); do
		tok="${argv[$i]}"
		case "$tok" in
		-*) ;;
		*)
			# An initial prompt. Never replayed into a resumed conversation.
			# Exact argv also lets us scan the discarded tail for a restriction;
			# leaving an earlier grant alive after dropping that restriction would
			# make the resumed process more powerful than the original.
			local j
			for ((j = i; j < n; j++)); do
				if _claude_is_restriction_flag "${argv[$j]%%=*}"; then
					dropped_restriction=1
					break
				fi
			done
			break
			;;
		esac

		case "$tok" in
		*=*)
			# `--flag=value` carries its own boundary; only its own content can
			# be unrepresentable.
			case "$tok" in
			*[[:space:]]*)
				_claude_is_restriction_flag "${tok%%=*}" && dropped_restriction=1
				continue
				;;
			esac
			out[${#out[@]}]="$tok"
			continue
			;;
		esac

		flag="$tok"
		case "$value_flags" in
		*" $flag "*) ;;
		*)
			out[${#out[@]}]="$tok"
			continue
			;;
		esac

		case "$variadic_flags" in
		*" $flag "*)
			# Commander-style variadic values continue until the next option.
			# Preserve every exact single-token value; dropping one restriction
			# value invalidates the complete replay set below.
			out[${#out[@]}]="$tok"
			local kept_value=0
			while [ $((i + 1)) -lt "$n" ]; do
				next="${argv[$((i + 1))]}"
				case "$next" in
				-*) break ;;
				esac
				i=$((i + 1))
				case "$next" in
				'' | *[[:space:]]*)
					_claude_is_restriction_flag "$flag" && dropped_restriction=1
					continue
					;;
				esac
				out[${#out[@]}]="$next"
				kept_value=1
			done
			if [ "$kept_value" -eq 0 ]; then
				unset "out[$((${#out[@]} - 1))]"
				out=(${out[@]+"${out[@]}"})
			fi
			continue
			;;
		esac

		# A value-taking option at the end of argv has no value to lose.
		if [ $((i + 1)) -ge "$n" ]; then
			out[${#out[@]}]="$tok"
			continue
		fi

		next="${argv[$((i + 1))]}"
		case "$next" in
		-*)
			# Optional-value options such as --debug may be followed directly by
			# another flag. Reprocess it on the next iteration rather than
			# consuming it as the optional value.
			out[${#out[@]}]="$tok"
			continue
			;;
		esac
		i=$((i + 1))
		case "$next" in
		'' | *[[:space:]]*)
			_claude_is_restriction_flag "$flag" && dropped_restriction=1
			continue
			;;
		esac
		out[${#out[@]}]="$tok"
		out[${#out[@]}]="$next"
	done

	[ "${#out[@]}" -gt 0 ] && printf '%s' "${out[*]}"
	# As with Copilot, signal that no remaining replay flags are safe once a
	# restriction was lost. The caller discards this partial output and resumes
	# with Claude's normal prompting defaults.
	[ "$dropped_restriction" -eq 1 ] && return 9
	return 0
}

# Copilot accepts zero positional arguments, so every bare token in its argv is
# an option value. `ps` has already lost the quoting, so a value that contained
# spaces arrives as several bare tokens -- and `cli_args` is a whitespace-joined
# string that cannot express it again. Restore would replay the extra words as
# positionals and Copilot exits with "too many arguments" before it can resume.
#
# Drop those options instead: a session that resumes with one flag missing beats
# a command line Copilot rejects outright. Variadic options are exempt because
# their several tokens round-trip correctly. Discovering the *variadic* set
# (rather than the single-valued one) is the fail-safe direction: if --help is
# unavailable we drop slightly too much rather than emit something invalid.
_copilot_drop_flattened_values() {
	local args="$1"
	local variadic
	variadic=" $(_copilot_variadic_flags) "

	# Word-split with pathname expansion off: argv is data, and a legitimate
	# quoted value such as `--allow-tool '*'` must not be expanded against the
	# save hook's working directory and persisted as a list of filenames.
	local reglob=""
	case "$-" in
	*f*) ;;
	*) reglob=1 ;;
	esac
	set -f
	# shellcheck disable=SC2206  # deliberate word-split of a flattened argv
	local -a words=($args)
	[ -n "$reglob" ] && set +f

	local -a out=()
	local -a run=()
	local i=0 n=${#words[@]} last_flag="" last_had_eq=0 keep w
	local dropped_permission=0

	while [ "$i" -lt "$n" ]; do
		case "${words[$i]}" in
		-*)
			out[${#out[@]}]="${words[$i]}"
			last_flag="${words[$i]%%=*}"
			# `--flag=value` carries its own boundary, so anything bare that
			# follows can only be the rest of a value whose quoting was lost.
			last_had_eq=0
			case "${words[$i]}" in
			*=*) last_had_eq=1 ;;
			esac
			i=$((i + 1))
			continue
			;;
		esac

		# Collect the whole run of consecutive bare tokens.
		run=()
		while [ "$i" -lt "$n" ]; do
			case "${words[$i]}" in
			-*) break ;;
			esac
			run[${#run[@]}]="${words[$i]}"
			i=$((i + 1))
		done

		# One bare token after a space-form option is its value, and unambiguous.
		#
		# The variadic exemption applies only to the space form: `--deny-tool a b`
		# really is two values, but `--deny-tool='shell(git push)'` reaches ps as
		# `--deny-tool=shell(git push)` and Copilot then reads the fragment as a
		# positional ("too many arguments"). An equals sign already delimited the
		# value, so anything bare after it is a leak either way.
		# Without exact argv we cannot tell `--deny-tool 'shell(git push)'` from
		# `--deny-tool a b`. For a *restricting* option, guessing wrong installs
		# a rule the user never wrote and quietly widens what the agent may do,
		# so ambiguity drops even though the option is variadic. Granting
		# options keep the exemption: mis-splitting one only narrows access.
		keep=1
		if [ "$last_had_eq" -eq 1 ]; then
			keep=0
		elif [ "${#run[@]}" -gt 1 ]; then
			keep=0
			if ! _copilot_is_restriction_flag "$last_flag"; then
				case "$variadic" in
				*" $last_flag "*) keep=1 ;;
				esac
			fi
		fi
		if [ "$keep" -eq 0 ] && _copilot_is_restriction_flag "$last_flag"; then
			dropped_permission=1
		fi

		if [ "$keep" -eq 1 ]; then
			for w in "${run[@]}"; do
				out[${#out[@]}]="$w"
			done
		elif [ -n "$last_flag" ] && [ "${#out[@]}" -gt 0 ]; then
			# Drop the option the unreconstructable value belonged to.
			unset "out[$((${#out[@]} - 1))]"
			out=(${out[@]+"${out[@]}"})
		fi
		last_had_eq=0
		last_flag=""
	done

	[ "${#out[@]}" -gt 0 ] && echo "${out[*]}"
	[ "$dropped_permission" -eq 1 ] && return 9
	return 0
}

# Strip a long option: --flag, --flag=val, or --flag val.
# Value (if space-separated) must not start with "-" to avoid consuming next flag.
# The pattern consumes the separator on BOTH sides and replaces the pair with a
# single space, so under /g the separator an adjacent repeat needs in order to
# match has already been eaten and only every other occurrence goes
# ("--flag a --flag b" left "--flag b" behind). Loop with t instead: each branch
# restarts on the whole pattern space, so the eaten separator does not matter.
#
# The loop terminates because each substitution removes one occurrence of the
# flag and the replacement -- a single space -- cannot create another. That
# argument fails only when the flag is itself empty or whitespace: then the
# pattern matches a lone space and writes a lone space back, and t branches
# forever. /g could not spin, so this is the class of input the loop made
# worse, and each helper refuses it first. No caller passes such a flag today
# (_discover_session_flags drops blank lines and every fallback entry starts
# with "--"), which is why the guard is here rather than at one call site.
_strip_long_opt() {
	case "$1" in '' | *[[:space:]]*) echo "$2"; return ;; esac
	echo "$2" | sed -E -e :a -e "s/(^| )$1(=[^ ]*| +[^- ][^ ]*)?( |$)/ /" -e ta
}

# Strip a short option: -X or -X val. Same t loop, same reason.
_strip_short_opt() {
	case "$1" in '' | *[[:space:]]*) echo "$2"; return ;; esac
	echo "$2" | sed -E -e :a -e "s/(^| )$1( +[^- ][^ ]*)?( |$)/ /" -e ta
}

# Strip a boolean long option (no value): --flag
_strip_bool_opt() {
	case "$1" in '' | *[[:space:]]*) echo "$2"; return ;; esac
	echo "$2" | sed -E -e :a -e "s/(^| )$1( |$)/ /" -e ta
}

# Strip known subcommands from args (e.g. "resume <id>" or "fork <id>").
# Usage: _strip_subcmds "args" subcmd1 subcmd2 ...
#
# Scans all args left-to-right. Each non-dash token is checked against the
# list of known subcommands. If it matches, the token and an optional
# following positional value (non-dash) are removed. Non-matching bare
# tokens (e.g. option values like "o3" in `--model o3 resume`) are
# skipped — scanning continues past them to find the actual subcommand.
_strip_subcmds() {
	# Word-split with pathname expansion off, like every other splitter here:
	# argv is data, and a value such as `-c 'x=["*.md"]'` must not be expanded
	# against the save hook's working directory.
	local reglob=""
	case "$-" in *f*) ;; *) reglob=1 ;; esac
	set -f
	# shellcheck disable=SC2206  # deliberate word-split of argv string
	local -a words=($1)
	[ -n "$reglob" ] && set +f
	shift
	local -a targets=("$@")
	local i=0 n=${#words[@]}
	while [ "$i" -lt "$n" ]; do
		case "${words[$i]}" in
		-*) i=$((i + 1)) ;;
		*)
			local matched=0 t
			for t in "${targets[@]}"; do
				if [ "${words[$i]}" = "$t" ]; then
					matched=1
					unset 'words[i]'
					local nxt=$((i + 1))
					if [ "$nxt" -lt "$n" ]; then
						case "${words[$nxt]}" in
						-*) ;;
						*) unset 'words[nxt]'; i=$((i + 1)) ;;
						esac
					fi
					break
				fi
			done
			i=$((i + 1))
			;;
		esac
	done
	[ "${#words[@]}" -gt 0 ] && echo "${words[*]}"
	return 0
}

# Discover session-identity flags from a tool's --help output.
# Matches long option names against a keyword pattern and emits lines of
# "long [short]" pairs (e.g. "--resume -r" or "--fork-session").
# Cached per tool in _SESSION_FLAGS_<tool> to avoid repeated --help calls.
_discover_session_flags() {
	local tool="$1" pattern="$2"
	local cache_var="_SESSION_FLAGS_${tool}"
	local cached="${!cache_var:-}"
	if [ -n "$cached" ]; then
		echo "$cached"
		return
	fi

	local help_out result=""
	local fallback_var="SESSION_FLAGS_FALLBACK_${tool}"
	local fallback="${!fallback_var:-}"
	help_out=$(_tool_help "$tool") || true
	if [ -n "$help_out" ]; then
		local line long short
		while IFS= read -r line; do
			long=$(echo "$line" | grep -oE -- '--[a-z][-a-z]*' | head -1) || continue
			echo "$long" | grep -qE "$pattern" || continue
			# Extract short flag: handles both "-X, --long" and "--long, -X" formats
			short=$(echo "$line" | grep -oE '(^|\s|,\s*)-[a-zA-Z](\s|,|$)' | grep -oE '\-[a-zA-Z]' | head -1 || true)
			result="${result}${long}${short:+ ${short}}
"
		done < <(echo "$help_out" | grep -E '^\s+(-[a-zA-Z],\s+)?--')
	fi

	if [ -n "$fallback" ]; then
		result="${result}${fallback}
"
	fi
	result=$(echo "$result" | sort -u | sed '/^$/d')
	printf -v "$cache_var" '%s' "${result:--}"
	[ -n "$result" ] && echo "$result"
	return 0
}

# Discover which session-identity subcommands a tool actually supports, by
# matching a pattern of candidate subcommand names against the tool's --help.
# Emits the confirmed subcommand names (one per line, in pattern order).
# Cached per tool in _SESSION_SUBCMDS_<tool> to avoid repeated --help calls:
# like _discover_session_flags this is called from extract_cli_args inside a
# $() subshell per pane, so the cache only pays off when warmed in main's shell.
_discover_session_subcmds() {
	local tool="$1" subcmd_pattern="$2"
	local cache_var="_SESSION_SUBCMDS_${tool}"
	local cached="${!cache_var:-}"
	if [ -n "$cached" ]; then
		[ "$cached" = "-" ] || echo "$cached"
		return 0
	fi

	# When --help is unavailable (tmux hooks may run with a limited PATH that
	# cannot resolve the binary), assume every candidate is supported so known
	# session subcommands are still stripped — matches prior behavior.
	local help_out subcmd result=""
	help_out=$(_tool_help "$tool") || true
	for subcmd in $(echo "$subcmd_pattern" | tr '|' ' '); do
		if [ -z "$help_out" ] || echo "$help_out" | grep -qw "$subcmd"; then
			result="${result}${subcmd}
"
		fi
	done
	result=$(echo "$result" | sed '/^$/d')
	printf -v "$cache_var" '%s' "${result:--}"
	[ -n "$result" ] && echo "$result"
	return 0
}

# Session-identity flag name patterns per tool.
# Matched against long option names from --help. Flag names are semantic
# (--resume always means resume), so new flags like --resume-from are
# auto-discovered without script changes.
SESSION_FLAG_PATTERN_claude='^--(resume|continue|session-id|fork-session|from-pr)$'
SESSION_FLAG_PATTERN_copilot='^--(connect|continue|interactive|name|prompt|resume|session-id)$'
SESSION_FLAG_PATTERN_opencode='^--session$'
SESSION_FLAG_PATTERN_pi='^--(session|resume|continue|fork)$'
# omp: --restore is --resume plus "go on with the interrupted turn", and is what
# a restored pane runs under -- left in, it would be replayed beside the fresh
# one on the next restore. --goal is launch-only: omp rejects it next to
# --resume/--restore. (The --from-* imports are booleans and are stripped as
# such in extract_cli_args -- see SESSION_BOOL_FLAGS_omp.)
SESSION_FLAG_PATTERN_omp='^--(session|resume|restore|continue|fork|goal)$'
SESSION_FLAG_PATTERN_agy='^--(conversation|continue|new-project)$'
SESSION_FLAG_PATTERN_grok='^--(resume|continue|session-id|fork-session)$'
SESSION_FLAG_PATTERN_cursor='^--(resume|continue|new-session-id)$'
# vibe: --resume [<id>] is the session selector (optional value, so the generic
# pass strips flag + one following token, matching clap's own reading);
# --continue/-c is boolean and lives in SESSION_BOOL_FLAGS_vibe instead.
SESSION_FLAG_PATTERN_vibe='^--resume$'
# codex uses subcommands (resume, fork), not --flags — handled separately.
SESSION_SUBCMD_PATTERN_codex='resume|fork'
# Codex resume/fork have subcommand-specific picker flags that must also
# be stripped (they are not top-level options and break restore if kept).
SESSION_SUBCMD_FLAGS_codex='--last --all --include-non-interactive'

# Static fallbacks for when <tool> --help is unavailable (tmux hooks may
# run with a limited PATH that cannot resolve the binary).
SESSION_FLAGS_FALLBACK_claude="--continue -c
--fork-session
--from-pr
--resume -r
--session-id"
# --name is included deliberately: `copilot --name x --resume=<id>` is rejected
# outright ("cannot be used with"), so a named session must lose its name to be
# resumable at all.
SESSION_FLAGS_FALLBACK_copilot="--connect
--continue
--interactive -i
--name -n
--prompt -p
--resume -r
--session-id"
SESSION_FLAGS_FALLBACK_opencode="--session -s"
SESSION_FLAGS_FALLBACK_pi="--continue -c
--fork
--resume -r
--session"
SESSION_FLAGS_FALLBACK_omp="--continue -c
--fork
--goal
--restore
--resume -r
--session"
# Launch-only selectors that never take a value. The generic pass above strips
# `--flag` together with a following non-option word, which is right for
# `--resume <id>` but would eat the first word of a prompt after a boolean:
# `omp --from-claude "Audit --auto-approve"` would lose `Audit`, and with it the
# positional boundary that keeps `--auto-approve` from being replayed as a flag.
# omp's one-time session imports must not run again on a resume.
SESSION_BOOL_FLAGS_omp="--from-claude --from-codex"
# vibe's -c/--continue picks this folder's last session; it takes no value, so
# it must be stripped as a boolean, never as a value-taking option.
SESSION_BOOL_FLAGS_vibe='-c --continue'
# agy's -r/--resume are deliberately absent: whether -r takes an optional
# value is unverified, and the stripper here would then consume the next word.
# agy_session.py --replay removes them, taking only an adjacent UUID along.
SESSION_FLAGS_FALLBACK_agy="--conversation
--continue -c
--new-project"
SESSION_FLAGS_FALLBACK_grok="--continue -c
--fork-session
--resume -r
--session-id -s"
SESSION_FLAGS_FALLBACK_cursor="--continue
--new-session-id
--resume"
SESSION_FLAGS_FALLBACK_vibe="--resume"

# Every helper that parses --help must be warmed in main's shell so its cache
# survives the per-pane extract_cli_args command substitutions. The Copilot
# wrapper also retains the existing variadic-option discovery warmup.
_warm_cli_arg_helpers() {
	local tool="$1"
	replay_load_tool_policy "$tool"
	_discover_option_value_flags "$tool" >/dev/null
	if replay_has_exclusions "$tool" flags; then
		_discover_replay_aliases "$tool" >/dev/null
		_discover_replay_optional_flags "$tool" >/dev/null
	fi
	[ "$tool" = "claude" ] && _claude_variadic_flags >/dev/null
	[ "$tool" = "copilot" ] && _copilot_variadic_flags >/dev/null
	return 0
}

SESSION_EXTRA_WARM_claude=_warm_cli_arg_helpers
SESSION_EXTRA_WARM_copilot=_warm_cli_arg_helpers
SESSION_EXTRA_WARM_opencode=_warm_cli_arg_helpers
SESSION_EXTRA_WARM_codex=_warm_cli_arg_helpers
SESSION_EXTRA_WARM_pi=_warm_cli_arg_helpers
SESSION_EXTRA_WARM_omp=_warm_cli_arg_helpers
SESSION_EXTRA_WARM_agy=_warm_cli_arg_helpers
SESSION_EXTRA_WARM_grok=_warm_cli_arg_helpers
SESSION_EXTRA_WARM_cursor=_warm_cli_arg_helpers
SESSION_EXTRA_WARM_vibe=_warm_cli_arg_helpers

# Pre-warm session-identity discovery once per tool present in a tab-separated
# MATCHES blob (tool name in field 2). extract_cli_args runs in a $() subshell
# per pane and the discovery helpers cache into a shell var that does not
# survive the subshell, so without warming in main's shell `<tool> --help`
# re-runs for every assistant pane (e.g. 8 claude panes => 8 × `claude --help`).
# Driven off the SESSION_*_PATTERN_<tool> tables so every assistant is covered —
# flag-based (claude/opencode/pi) and subcommand-based (codex) alike — and new
# tools warm automatically once they gain a pattern, with no hardcoded list.
_warm_session_discovery() {
	local matches="$1"
	[ -n "$matches" ] || return 0
	local tool flag_pat sub_pat extra_warm
	while IFS= read -r tool; do
		# Skip blanks and names that are not valid shell identifier suffixes:
		# the indirect expansions below would otherwise abort under set -e.
		case "$tool" in
		'' | *[!A-Za-z0-9_]*) continue ;;
		esac
		# Populate the help cache in *this* shell. The discovery helpers below
		# read it through $(), where their own cache write would be discarded --
		# so without this direct call `<tool> --help` re-execs for every pane.
		_tool_help "$tool" >/dev/null

		flag_pat="SESSION_FLAG_PATTERN_${tool}"
		sub_pat="SESSION_SUBCMD_PATTERN_${tool}"
		if [ -n "${!flag_pat:-}" ]; then
			_discover_session_flags "$tool" "${!flag_pat}" >/dev/null
		fi
		if [ -n "${!sub_pat:-}" ]; then
			_discover_session_subcmds "$tool" "${!sub_pat}" >/dev/null
		fi
		# Per-tool extras that also parse --help and cache into a shell var.
		extra_warm="SESSION_EXTRA_WARM_${tool}"
		if [ -n "${!extra_warm:-}" ]; then
			"${!extra_warm}" "$tool" >/dev/null
		fi
	done < <(printf '%s\n' "$matches" | cut -f2 | sort -u)
	return 0
}

# --- CLI args extraction ---

# Extract CLI args from a process's full command line, stripping the binary
# name/path and tool-specific session/resume arguments.
#
# Usage: extract_cli_args <tool> <full_args_from_ps>
# Returns: replayable options and their recognized values as a single
# whitespace-normalized string. Positional arguments are omitted.
#
# Session-identity flags are discovered dynamically from <tool> --help,
# matched by name pattern. This keeps stripping in sync with the installed
# tool version without manual flag list maintenance.
extract_cli_args() {
	local tool="$1" raw_args="$2" pid="${3:-}"
	local _COPILOT_DROPPED_PERMISSION=0
	replay_load_tool_policy "$tool"
	# Kiro and Rovo restores ignore saved flags, so there is nothing to extract.
	if [ "$tool" = "kiro" ] || [ "$tool" = rovo ]; then
		echo ""
		return
	fi

	# Strip binary name/path: remove first token (which is the binary or /path/to/binary).
	local args="${raw_args#* }"
	# If there was no space (bare binary name), args equals raw_args — set to empty
	if [ "$args" = "$raw_args" ]; then
		echo ""
		return
	fi

	# Node.js processes (claude, codex) may show a second token that is the
	# script path, e.g. `claude /usr/local/bin/claude --resume ...`.
	# Strip any leading token that is a path ending in the tool binary name.
	local first_arg="${args%% *}"
	case "$first_arg" in
	*/"$tool")
		args="${args#"$first_arg"}"
		args="${args# }"
		;;
	esac

	# Current Cursor launchers insert Node's `--use-system-ca` plus the packaged
	# index.js before the user's argv. They are implementation details, not
	# Cursor options; replaying them makes index.js look like an initial prompt
	# and discards every real flag after it.
	if [ "$tool" = "cursor" ]; then
		case "$args" in
		--use-system-ca\ *)
			local cursor_runtime_tail cursor_runtime_script
			cursor_runtime_tail="${args#--use-system-ca }"
			cursor_runtime_script="${cursor_runtime_tail%% *}"
			case "$cursor_runtime_script" in
			*/index.js)
				args="${cursor_runtime_tail#"$cursor_runtime_script"}"
				args="${args# }"
				;;
			esac
			;;
		esac
	fi

	# Same preference for Claude: where the kernel still has the boundaries, a
	# path with a space in it is recognised instead of being cut at the first
	# space and replayed as a fragment. The strippers below run on the result
	# either way, and are a no-op on the parts this already settled.
	if [ "$tool" = "claude" ]; then
		local exact_claude="" exact_claude_rc=0
		exact_claude=$(_claude_args_from_exact_argv "$pid") || exact_claude_rc=$?
		if [ "$exact_claude_rc" -eq 9 ]; then
			args=""
		elif [ "$exact_claude_rc" -eq 0 ]; then
			args="$exact_claude"
		fi
	fi

	# `ps` flattens argv and loses the quoting boundary around a multi-word
	# Copilot --prompt/-p and --interactive/-i values. Token-wise stripping
	# could therefore replay trailing prompt words as positional args and make
	# resume fail. Keep flags before the initial prompt, but drop it and
	# everything after it.
	if [ "$tool" = "copilot" ]; then
		# Prefer exact argv where the kernel still has it; the heuristics below
		# only run when boundaries are genuinely unrecoverable (macOS/BSD).
		local exact_args="" exact_rc=0
		exact_args=$(_copilot_args_from_exact_argv "$pid") || exact_rc=$?
		local have_exact=0
		if [ "$exact_rc" -ne 1 ]; then
			have_exact=1
			args="$exact_args"
			[ "$exact_rc" -eq 9 ] && _COPILOT_DROPPED_PERMISSION=1
		fi
		args=$(echo "$args" | sed -E \
			-e 's/(^| )--prompt([= ].*)?$//' \
			-e 's/(^| )-p([= ].*)?$//' \
			-e 's/(^| )--interactive([= ].*)?$//' \
			-e 's/(^| )-i([= ].*)?$//')
		# Before the session-flag pass, while each value is still adjacent to the
		# option it belongs to: the strippers below consume only one token, which
		# would leave the tail of a flattened multi-word value stranded as a
		# positional.
		if [ "$have_exact" -eq 0 ]; then
			local flat_rc=0
			args=$(_copilot_drop_flattened_values "$args") || flat_rc=$?
			[ "$flat_rc" -eq 9 ] && _COPILOT_DROPPED_PERMISSION=1
		fi
		# Restore always resumes interactively, and Copilot refuses --attachment
		# there ("only supported in non-interactive prompt mode"). The prompt
		# truncation above misses it whenever it was written *before* the prompt,
		# so drop it explicitly wherever it sat. Verified against 1.0.78; the
		# other non-interactive-flavored flags (--silent, --share, --share-gist,
		# --enable-memory) resume without complaint and are left alone.
		args=$(_strip_long_opt '--attachment' "$args")
		# Copilot hides --worktree/-w and --cloud from --help, so the discovery
		# pattern can never learn them, yet both are refused alongside --resume
		# ("cannot be used with"). Strip them explicitly. Verified on 1.0.78.
		args=$(_strip_long_opt '--worktree' "$args")
		args=$(_strip_short_opt '-w' "$args")
		args=$(_strip_bool_opt '--cloud' "$args")
		if [ "$_COPILOT_DROPPED_PERMISSION" -eq 1 ]; then
			# Once a restriction is lost, no remaining flag set is provably
			# equivalent: granular grants, MCP enablement, path allowances, and
			# future permission flags can all interact with it. Replay no flags
			# and let bare resume return to Copilot's prompting defaults.
			args=""
		fi
	fi

	# agy's Go-style help omits value placeholders. Drop prompt/print modes
	# before replay, and let each restored process choose a new log file.
	if [ "$tool" = "agy" ]; then
		args=$(python3 "$PY_DIR/agy_session.py" --replay "$pid" "$raw_args" "$(_discover_option_value_flags agy)")
	fi

	# vibe's headless modes are one-shot work, never a long-lived session:
	# restore always resumes interactively. `-p`/`--prompt` swallows the rest
	# of the flattened argv (the prompt text), so truncate there, and
	# --prompt-file is headless-only and is stripped with its value.
	if [ "$tool" = "vibe" ]; then
		args=$(echo "$args" | sed -E \
			-e 's/(^| )--prompt([= ].*)?$//' \
			-e 's/(^| )-p([= ].*)?$//')
		args=$(_strip_long_opt '--prompt-file' "$args")
	fi

	# Strip value-less launch selectors on their own, leaving any following
	# word in place as the positional it is.
	local bool_flags_var="SESSION_BOOL_FLAGS_${tool}" bool_flag
	for bool_flag in ${!bool_flags_var:-}; do
		args=$(_strip_bool_opt "$bool_flag" "$args")
	done

	# Strip tool-specific session/resume flags.
	local pattern_var="SESSION_FLAG_PATTERN_${tool}"
	local pattern="${!pattern_var:-}"
	local subcmd_var="SESSION_SUBCMD_PATTERN_${tool}"
	local subcmd_pattern="${!subcmd_var:-}"

	if [ -n "$pattern" ]; then
		local flags line long short
		flags=$(_discover_session_flags "$tool" "$pattern")
		if [ "$flags" != "-" ] && [ -n "$flags" ]; then
			while IFS= read -r line; do
				long="${line%% *}"
				short="${line#"$long"}"
				short="${short# }"
				args=$(_strip_long_opt "$long" "$args")
				[ -n "$short" ] && args=$(_strip_short_opt "$short" "$args")
			done < <(printf '%s\n' "$flags")
		fi
	fi

	if [ -n "$subcmd_pattern" ]; then
		local subcmd
		local -a confirmed_subcmds=()
		while IFS= read -r subcmd; do
			[ -n "$subcmd" ] && confirmed_subcmds+=("$subcmd")
		done < <(_discover_session_subcmds "$tool" "$subcmd_pattern")
		if [ "${#confirmed_subcmds[@]}" -gt 0 ]; then
			args=$(_strip_subcmds "$args" "${confirmed_subcmds[@]}")
			# Strip subcommand-specific picker flags (e.g. codex resume --last)
			local subcmd_flags_var="SESSION_SUBCMD_FLAGS_${tool}"
			local subcmd_flags="${!subcmd_flags_var:-}"
			local flag
			for flag in $subcmd_flags; do
				args=$(_strip_bool_opt "$flag" "$args")
			done
		fi
	fi

	# Strip credential-bearing flags so plaintext keys are never persisted to the
	# sidecar JSON. Shared with the restore path via lib-detect.sh so the two
	# cannot drift. A user who launched with an inline key will restore without
	# it; the flag name (never its value) is logged so the difference is visible.
	args=$(strip_credential_flags "$args" "$tool cli_args")

	# A remaining positional is an initial prompt (or, for OpenCode, a project
	# path already represented by pane cwd). Never replay it into a resumed
	# conversation. Preserve recognized separate option values such as
	# `--model sonnet`; a boolean option followed by a prompt is not mistaken for
	# a value because option arity comes from --help rather than adjacency.
	args=$(_drop_positional_args "$tool" "$args")
	if replay_has_exclusions "$tool" flags; then
		args=$(replay_filter_cli_args "$tool" "$args")
	fi

	# Normalize whitespace: collapse multiple spaces, trim leading/trailing
	echo "$args" | sed -E 's/  +/ /g; s/^ //; s/ $//'
}

# Resolve all detected assistant candidates for one pane and emit at most one
# session entry (first resolvable candidate in BFS order).
#
# Defers ambiguous or potentially stale fallbacks:
#   pass 1: PID-specific native state only
#   pass 2: cwd-scoped DB/transcript fallbacks and Copilot launcher-argv fallback
resolve_pane_candidates() {
	local pane_target="$1"
	local pane_cwd="$2"
	local pane_tty="$3"
	local pane_candidates="$4"
	local us="$5"
	local has_assoc_cache="$6"
	local state_cache_file="$7"
	local parts_file="$8"
	# The parts pane_target is composed from. Saved separately so restore never
	# has to parse a target whose session name may itself contain ':' or '.'.
	local pane_session="${9:-}"
	local pane_window="${10:-}"
	local pane_pane_index="${11:-}"

	local resolved=0 first_tool="" first_pid="" first_args=""
	for pass in 1 2; do
		[ "$resolved" -eq 1 ] && break
		local allow_deferred_fallback=0
		[ "$pass" -eq 2 ] && allow_deferred_fallback=1
		while IFS="$us" read -r cand_tool cand_pid cand_args; do
			[ -z "$cand_tool" ] && continue
			if [ -z "$first_tool" ]; then
				first_tool="$cand_tool"
				first_pid="$cand_pid"
				first_args="$cand_args"
			fi

			# Pass 2 is only for fallbacks that can misidentify a live session:
			# Claude's cwd-scoped transcript, OpenCode's cwd-scoped DB, Copilot's
			# possibly stale loader argv, and vibe's cwd-scoped meta.json lookup.
			if [ "$pass" -eq 2 ]; then
				case "$cand_tool" in
				claude | opencode | copilot | vibe) ;;
				*) continue ;;
				esac
			fi

			local cached="" cached_sid="" cached_model="" cached_env="null"
			if [ "$has_assoc_cache" -eq 1 ]; then
				cached="${STATE_CACHE[$cand_pid]:-}"
			elif [ -s "$state_cache_file" ]; then
				cached=$(awk -F"$us" -v p="$cand_pid" '$1 == p {for(i=2;i<=NF;i++) printf "%s%s",$i,(i<NF?FS:""); print ""; exit}' "$state_cache_file")
			fi
			if [ -n "$cached" ]; then
				cached_sid="${cached%%"$us"*}"
				local _rest="${cached#*"$us"}"
				cached_model="${_rest%%"$us"*}"
				cached_env="${_rest#*"$us"}"
				[ -z "$cached_env" ] && cached_env="null"
			fi

			local session_id="" copilot_state_dir=""
			if [ "$cand_tool" = "copilot" ]; then
				copilot_state_dir=$(copilot_session_state_dir "$cand_args" "$cand_pid")
			fi
			case "$cand_tool" in
			claude)
				session_id="$cached_sid"
				# Keep legacy fallback behavior when cache misses, then permit the
				# ambiguous cwd lookup only during resolver pass 2.
				[ -z "$session_id" ] && session_id=$(get_claude_session "$cand_pid" "$cand_args" "$pane_cwd" "$allow_deferred_fallback" || true)
				;;
			cursor)
				session_id="$cached_sid"
				[ -z "$session_id" ] && session_id=$(get_cursor_session "$cand_pid" "$cand_args" || true)
				;;
			copilot) session_id=$(get_copilot_session "$cand_pid" "$cand_args" "$allow_deferred_fallback" "$copilot_state_dir" || true) ;;
			opencode)
				session_id="$cached_sid"
				[ -z "$session_id" ] && session_id=$(get_opencode_session "$cand_pid" "$cand_args" "$pane_cwd" "$allow_deferred_fallback" || true)
				;;
			codex) session_id=$(get_codex_session "$cand_pid" "$cand_args" "$pane_cwd" || true) ;;
			pi) session_id=$(get_pi_session "$cand_pid" "$cand_args" "$pane_cwd" || true) ;;
			omp) session_id=$(get_omp_session "$cand_pid" "$cand_args" "$pane_cwd" "$pane_tty" || true) ;;
			agy) session_id=$(get_agy_session "$cand_pid" "$cand_args" "$pane_cwd" || true) ;;
			grok) session_id=$(get_grok_session "$cand_pid" "$cand_args" || true) ;;
			rovo) session_id=$(get_rovo_session "$cand_pid" "$pane_cwd" "$cand_args" || true) ;;
			kiro) session_id=$(get_kiro_session "$cand_pid" "$cand_args" || true) ;;
			vibe) session_id=$(get_vibe_session "$cand_pid" "$cand_args" "$pane_cwd" "$allow_deferred_fallback" || true) ;;
			esac

			if [ -n "$session_id" ]; then
				local cli_args model="" env_json="null" state_file="" state_root="" cursor_binary=""
				cli_args=$(extract_cli_args "$cand_tool" "$cand_args" "$cand_pid")
				if [ "$cand_tool" = "cursor" ]; then
					cursor_binary=$(cursor_binary_from_args "$cand_args")
				fi
				model="$cached_model"
				env_json="$cached_env"
				state_root=$(pinned_state_root "$cand_tool" "$cand_pid" "$copilot_state_dir")

				# If cache wasn't available, fall back to direct state-file enrichment.
				case "$cand_tool" in
				claude) state_file="$STATE_DIR/claude-${cand_pid}.json" ;;
				cursor) state_file="$STATE_DIR/cursor-${cand_pid}.json" ;;
				opencode) state_file="$STATE_DIR/opencode-${cand_pid}.json" ;;
				esac
				if [ -n "$state_file" ] && [ -f "$state_file" ]; then
					[ -z "$model" ] && model=$(jq -r '.model // empty' "$state_file" 2>/dev/null || true)
					if [ "$env_json" = "null" ]; then
						env_json=$(jq -c '.env // null' "$state_file" 2>/dev/null || echo "null")
					fi
				fi
				env_json=$(merge_process_env "$cand_pid" "$env_json")
				if replay_has_exclusions "$cand_tool" env; then
					env_json=$(replay_filter_env "$cand_tool" "$env_json")
				fi

				[ -n "$model" ] || model=$(model_from_args "$cand_args")

				if replay_flag_is_dropped "$cand_tool" --model; then model=""; fi

				# Write TSV for batch JSON conversion (replaces per-entry jq -n).
				# New columns are appended so the existing indices stay put.
				tsv_row "$pane_target" "$cand_tool" "$session_id" "$pane_cwd" "$cand_pid" "$model" "$cli_args" "$env_json" "$state_root" \
					"$pane_session" "$pane_window" "$pane_pane_index" "$cursor_binary" >>"$parts_file"

				case "$cand_tool" in
				claude) register_claude_session_id "$session_id" ;;
				codex) register_codex_session_id "$session_id" ;;
				pi) register_pi_session_id "$session_id" ;;
				omp) register_omp_session_id "$session_id" ;;
				esac
				resolved=1
				break
			fi
		done < <(printf '%s\n' "$pane_candidates")
	done

	if [ "$resolved" -eq 0 ] && [ -n "$first_tool" ]; then
		if ! handle_sessionless_relaunch "$pane_target" "$first_tool" "$first_pid" "$first_args" "$pane_cwd" 1; then
			UNRESOLVED_PANES=$((UNRESOLVED_PANES + 1))
		fi
	fi
}

# --- Watchdog (defense-in-depth) ---

# Print root plus all of its descendant PIDs, one per line, from a fresh ps
# snapshot. Portable across macOS and Linux (no pgrep/pkill/setsid needed).
# The fixpoint loop over the parent map handles arbitrary tree depth regardless
# of the order ps lists processes in.
descendant_pids() {
	local root="$1"
	ps -eo pid= -o ppid= 2>/dev/null | awk -v root="$root" '
		{ pid[NR] = $1; parent[$1] = $2 }
		END {
			seen[root] = 1
			changed = 1
			while (changed) {
				changed = 0
				for (i = 1; i <= NR; i++) {
					p = pid[i]
					if (!(p in seen) && (parent[p] in seen)) {
						seen[p] = 1
						changed = 1
					}
				}
			}
			for (p in seen) print p
		}'
}

# Send signal $1 to each remaining PID in $2.. (best-effort; already-exited
# PIDs are ignored). Takes an explicit list so a caller can capture a PID set
# once and signal that exact set later, even if the tree has since changed.
signal_pids() {
	local sig="$1" pid
	shift
	for pid in "$@"; do
		kill "-$sig" "$pid" 2>/dev/null || true
	done
}

# Space-separated descendants of $root, excluding $root itself and $skip (the
# watchdog's own PID).
# shellcheck disable=SC2178,SC2128  # out is a plain string, not an array
victim_pids() {
	local root="$1" skip="$2" pid out=""
	for pid in $(descendant_pids "$root"); do
		[ "$pid" = "$root" ] && continue
		[ "$pid" = "$skip" ] && continue
		out="$out $pid"
	done
	printf '%s' "$out"
}

# Reap every descendant of $root once (NOT $root, never $skip). Retained as a
# tested one-shot utility; save_watchdog uses the snapshot-based logic below.
reap_descendants() {
	local root="$1" skip="$2" sig="$3"
	# shellcheck disable=SC2086,SC2046  # deliberate word-split of PID list
	signal_pids "$sig" $(victim_pids "$root" "$skip")
}

# Background watchdog: a bounded hard deadline for the whole save hook. After
# SAVE_TIMEOUT seconds it SIGTERMs the current worker subprocesses so a wedged
# command substitution unblocks and main can finish cleanly. If the hook is
# still alive after a short grace period it escalates to SIGKILL — over both the
# original victim set (covering children reparented away by the TERM) and a
# fresh snapshot (covering workers spawned since) — and finally kills main
# itself, so the hook can never run past the deadline regardless of what it does
# after the first reap.
save_watchdog() {
	local target="$1" selffile="$2" firedfile="$3" self="" victims fresh
	# A signal-kill (normal-exit cleanup) terminates this subshell outright and
	# skips the reap. `|| exit 0` only guards a non-signal early return.
	sleep "$SAVE_TIMEOUT" || exit 0

	# Mark ourselves "fired". From here on, stop_save_watchdog will NOT cancel
	# us: once the deadline is reached we must run the escalation to completion,
	# even if killing a worker lets main unblock and exit during the grace below.
	# Otherwise a TERM-surviving grandchild reparented off that worker would be
	# stranded when main's exit cancelled us mid-grace.
	echo fired >"$firedfile" 2>/dev/null || true

	# Learn our own PID (written by main after fork) so we never reap ourselves.
	# bash 3.2 has no $BASHPID, and a subshell's $$ is the parent's, so main
	# hands us our PID through this file instead.
	[ -f "$selffile" ] && self=$(cat "$selffile" 2>/dev/null || true)

	# Round 1: TERM the current workers so a merely-wedged save can unblock and
	# finish cleanly during the grace period.
	victims=$(victim_pids "$target" "$self")
	# Tell main the victim set is final. A worker main forks from now on is not
	# in it and will not be TERMed, which is what lets main publish a save whose
	# lookups only started after this point (see publish_sidecar). Written
	# after the capture, never before: "fired" alone must not be read as "my
	# lookups are safe", or one forked between the two would be TERMed unseen.
	echo captured >>"$firedfile" 2>/dev/null || true
	# shellcheck disable=SC2086
	signal_pids TERM $victims
	sleep 2 || true

	# Escalate the captured victims to SIGKILL UNCONDITIONALLY — a TERM survivor
	# is a leak whether or not main recovered, and it may have been reparented
	# away from main's tree (so it is no longer reachable from $target). Then, if
	# the hook itself is still alive, also KILL any workers spawned since and the
	# hook process, enforcing the hard deadline.
	# shellcheck disable=SC2086
	signal_pids KILL $victims
	if kill -0 "$target" 2>/dev/null; then
		fresh=$(victim_pids "$target" "$self")
		# shellcheck disable=SC2086
		signal_pids KILL $fresh
		kill -KILL "$target" 2>/dev/null || true
	fi

	# Report last, and to STDERR only — never to LOG_FILE. When the hang is a
	# stalled RESURRECT_DIR filesystem, a file write here would block this
	# (now orphaned) watchdog forever, and one would pile up per save cycle —
	# exactly the process accumulation the deadline exists to prevent. stderr is
	# the hook's own descriptor, not the stalled filesystem, so it can't block on
	# it; tmux-resurrect surfaces it wherever it captures hook output.
	echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] save hook exceeded ${SAVE_TIMEOUT}s; terminated stuck save (watchdog)" >&2
}

# Stop the watchdog on normal completion. If it has already fired (reached the
# deadline), leave it alone: it is escalating and must finish, and it will exit
# on its own within the grace window. Otherwise snapshot the watchdog subtree
# and signal the captured PIDs, so a sleep child reparented between the two
# steps is still killed by PID (no orphans).
stop_save_watchdog() {
	[ -n "${WATCHDOG_PID:-}" ] || return 0
	if [ -s "${WATCHDOG_FIRED_FILE:-/nonexistent}" ]; then
		WATCHDOG_PID=""
		return 0
	fi
	# shellcheck disable=SC2046
	signal_pids TERM $(descendant_pids "$WATCHDOG_PID")
	WATCHDOG_PID=""
}

# Rename the freshly built sidecar into place -- unless the watchdog fired
# while session lookups were running. Its SIGTERM unblocks a wedged lookup
# precisely so main can finish, but that lookup returned nothing. Usually the
# TERM also takes the lookup's $() subshell and `set -e` ends the save; if the
# subshell wins the race and returns empty first, main carries on and the
# snapshot is missing that pane. Publishing it would silently drop a session
# the previous sidecar still holds, so such a save keeps the previous sidecar.
#
# A deadline reached *before* the lookups started (a `<tool> --help` probe that
# hung during warm-up, say) is different: the probe degrades to the pinned flag
# fallbacks by design, the lookups then run untouched, and the snapshot is
# complete. WATCHDOG_FIRED_BEFORE_LOOKUPS records that case so a tool whose
# --help always hangs cannot freeze the sidecar forever. It is only set once
# the watchdog has captured its TERM victims: a lookup forked after that
# capture cannot be among them.
#
# On a failed rename the temp file is left for the caller's EXIT trap.
#
# Reported on stderr only, like the watchdog's own diagnostic: the log may sit
# on the stalled filesystem that caused the timeout.
publish_sidecar() {
	local tmp="$1"
	if [ "${WATCHDOG_FIRED_BEFORE_LOOKUPS:-0}" != 1 ] && [ -s "${WATCHDOG_FIRED_FILE:-/nonexistent}" ]; then
		rm -f "$tmp"
		echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] save hook reached its ${SAVE_TIMEOUT}s deadline; session lookups were interrupted, keeping previous $OUTPUT_FILE" >&2
		return 1
	fi
	mv -f "$tmp" "$OUTPUT_FILE"
}

# --- Main ---

# Save flow: snapshot the process table and the tmux pane table once each,
# resolve every pane's assistant and session id from those snapshots, then
# publish the sidecar JSON and log how many sessions were saved. Arms a
# watchdog first so a hung session lookup cannot wedge tmux-resurrect's save,
# and clears every temp file on any exit path.
#
# Usage: main (no arguments; reads tmux options and the live process table)
main() {
	# Reset per-run: the script is sourceable, so main() can be entered more
	# than once in one shell and a stale count would carry over.
	UNRESOLVED_PANES=0
	PS_FILE=$(mktemp)
	PANE_FILE=$(mktemp)
	PARTS_FILE=$(mktemp)
	RELAUNCH_PARTS_FILE=$(mktemp)
	STATE_CACHE_FILE=$(mktemp)
	WATCHDOG_PID=""
	WATCHDOG_SELF_FILE=""
	WATCHDOG_FIRED_FILE=""
	WATCHDOG_FIRED_BEFORE_LOOKUPS=0
	SESSIONS_TMP=""
	OUTPUT_TMP=""
	# stop_save_watchdog MUST run before the rm: it reads WATCHDOG_FIRED_FILE to
	# decide whether the watchdog has already fired (and so must not be cancelled).
	# Deleting that file first would make the fired-check always fail, cancelling a
	# mid-escalation watchdog and defeating the whole grandchild-leak guarantee.
	trap 'stop_save_watchdog; rm -f "$PS_FILE" "$PANE_FILE" "$PARTS_FILE" "$RELAUNCH_PARTS_FILE" "$STATE_CACHE_FILE" "${WATCHDOG_SELF_FILE:-}" "${WATCHDOG_FIRED_FILE:-}" "${RELAUNCH_LEDGER_TMP:-}" "${SESSIONS_TMP:-}" "${OUTPUT_TMP:-}"' EXIT INT TERM

	# Arm the watchdog (unless disabled with a 0/invalid timeout).
	if [ "$SAVE_TIMEOUT" -gt 0 ]; then
		WATCHDOG_SELF_FILE=$(mktemp)
		WATCHDOG_FIRED_FILE=$(mktemp)  # empty until the watchdog reaches the deadline
		# Detach the watchdog's stdout (>/dev/null) so, if it lingers after firing,
		# it never holds the hook's stdout open and delay the caller. Its stderr is
		# kept for the timeout diagnostic.
		save_watchdog "$$" "$WATCHDOG_SELF_FILE" "$WATCHDOG_FIRED_FILE" >/dev/null &
		WATCHDOG_PID=$!
		# Hand the watchdog its own PID (so it can exclude itself when reaping),
		# then drop it from the job table so a normal-exit kill doesn't emit a
		# "Terminated" job notification onto the hook's stderr.
		echo "$WATCHDOG_PID" >"$WATCHDOG_SELF_FILE"
		disown "$WATCHDOG_PID" 2>/dev/null || true
	fi

	# Timestamp for the JSON output envelope
	local SAVE_TS
	SAVE_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)

	# Snapshot process table and pane info to temp files (each read once)
	ps -eo pid= -o ppid= -o args= >"$PS_FILE" 2>/dev/null
	if [ ! -s "$PS_FILE" ]; then
		log "ps snapshot failed or empty, skipping save"
		rm -f "$PS_FILE" "$PANE_FILE" "$PARTS_FILE" "$RELAUNCH_PARTS_FILE"
		return 1
	fi
	# Three tagged records per pane, each ending in the one field that may
	# itself contain the '|' delimiter (the session name / the pane path / the
	# session group). Everything before it is '|'-free — a pane id, a pid,
	# numeric indices, a /dev/... tty — so awk can peel those off the front by
	# position and take the rest verbatim. Emitting each free-form field on its
	# own record is what keeps them from shifting each other.
	#
	# A control-character delimiter would be simpler but is not portable: tmux
	# < 3.7 rewrites those in -F output, and differently per version (3.4 emits
	# the octal escape, 3.5 the hex escape, 3.6 an underscore).
	#
	# All three records join on #{pane_id}, not #{pane_pid}: it is '%' plus
	# digits (so still delimiter-free), and tmux never reuses one within a
	# server, whereas the kernel can hand a dead pane's pid to a new one
	# between separate list-panes calls and silently pair one pane's metadata
	# with another's cwd.
	#
	# The three calls are separate snapshots. A pane with P but no C saves an
	# empty cwd; without G it uses the membership fallback. A pane with no P
	# record is not saved.
	#
	# G carries #{session_group}, which is the same for every member of a
	# tmux session group and is what lets the awk pass prefer a group's own
	# member name over whichever one list-panes happened to list last. A pane
	# is listed once per session it belongs to, so an ungrouped membership
	# reported after the grouped ones produces an empty G row here too.
	{
		tmux list-panes -a -F "P|#{pane_id}|#{pane_pid}|#{window_index}|#{pane_index}|#{pane_tty}|#{session_name}"
		tmux list-panes -a -F "C|#{pane_id}|#{pane_current_path}"
		tmux list-panes -a -F "G|#{pane_id}|#{session_group}"
	} >"$PANE_FILE"

	# --- Single awk pass: detect assistant tools across ALL pane process trees ---
	# Replaces ~200 separate echo|awk pipe invocations with one pass.
	# Reads pane list + ps snapshot, builds process tree in memory,
	# BFS-walks descendants for each pane PID, detects tools.
	# Output (tab-delimited):
	#   target\ttool\ttool_pid\ttool_args\tcwd\tpane_tty\tsession\twindow\tindex
	# The session/window/index columns are appended rather than inserted so that
	# `cut -f2` in _warm_session_discovery() still selects the tool.
	# NOTE: emit all candidates per pane (pane PID + descendants) in BFS order.
	# The shell pass below preserves legacy two-pass OpenCode behavior:
	# 1) PID-specific only, then 2) DB fallback.
	local MATCHES
	MATCHES=$(awk \
		-f "$SCRIPT_DIR/lib-detect.awk" \
		-f "$SCRIPT_DIR/save-assistant-sessions.awk" \
		"$PANE_FILE" "$PS_FILE")

	rm -f "$PS_FILE" "$PANE_FILE"

	# Both must run before the cache glob below and before any get_*_session call,
	# so the pass sees the migrated files and not the reaped ones.
	migrate_legacy_state_files
	reap_stale_state_files

	# --- Pre-cache all state files in one jq call (requires jq 1.7+) ---
	# Replaces ~58 per-file jq invocations with one jq + bash associative array.
	# Uses jq 1.7+ input_filename to map filenames to PIDs.
	# Keys: PID. Values: session_id<US>model<US>env_json
	# Delimiter: US (unit separator \x1f) instead of TAB because bash read
	# collapses consecutive whitespace IFS characters (including TAB),
	# silently merging empty fields with the next non-empty field.
	#
	# Tradeoff: jq aborts at the first parse error (jqlang/jq#1942), so a
	# corrupt state file drops cache entries for files listed after it. Those
	# sessions fall through to per-session extraction (--resume args, per-file
	# jq in get_*_session) and still save correctly — just without the batch
	# speedup. Corrupt files are rare (hooks write atomically) and transient
	# (overwritten on next hook invocation). Pre-validating with `jq empty`
	# per file costs ~190ms (60 files), which negates the entire batch gain.
	local US=$'\x1f'
	local HAS_ASSOC_CACHE=0
	# Feature-detect jq 1.7+ (input_filename support). Use echo+pipe so jq
	# has valid JSON input — /dev/null has no content and causes a parse error.
	if echo '{}' | jq 'input_filename' >/dev/null 2>&1; then
		local state_files=()
		for _f in "$STATE_DIR"/claude-*.json "$STATE_DIR"/cursor-*.json "$STATE_DIR"/opencode-*.json; do
			[ -f "$_f" ] && state_files+=("$_f")
		done
		if [ ${#state_files[@]} -gt 0 ]; then
			jq -r '[
					(input_filename | split("/") | .[-1] | split("-")[1:] | join("-") | rtrimstr(".json")),
					(.session_id // ""),
					(.model // ""),
					((.env // null) | tojson)
				] | join("\u001f")' "${state_files[@]}" 2>/dev/null >"$STATE_CACHE_FILE" || true

			if [ "${BASH_VERSINFO[0]:-0}" -ge 4 ] && [ -s "$STATE_CACHE_FILE" ]; then
				HAS_ASSOC_CACHE=1
				# shellcheck disable=SC2034
				declare -A STATE_CACHE
				while IFS="$US" read -r _pid _sid _model _env; do
					STATE_CACHE["$_pid"]="$_sid$US$_model$US$_env"
				done <"$STATE_CACHE_FILE"
			elif [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] && [ -s "$STATE_CACHE_FILE" ]; then
				log "bash < 4 detected; associative cache disabled (falling through to direct state-file reads)"
			fi
		fi
	else
		log "jq < 1.7 detected; state file cache disabled (falling through to per-file reads)"
	fi

	# Reserve every Claude ID already owned by PID-specific state before resolving
	# panes one by one. Otherwise an earlier pane's ambiguous cwd fallback could
	# claim a later pane's exact state-file session and restore both panes into the
	# same conversation. Explicit selectors in argv are reserved for the same
	# reason. reserve_claude_candidate_sessions() handles jq 1.6 and a partial
	# cache without adding per-file jq calls to the healthy jq 1.7 path.
	reserve_claude_candidate_sessions "$MATCHES" "$US" "$STATE_CACHE_FILE"

	# Pre-warm session-identity discovery so the per-pane $() subshells inherit
	# a populated cache instead of each re-running `<tool> --help`. Warming must
	# happen here in main's shell — the subshells cannot write back into it.
	# Only tools present in MATCHES are warmed (see _warm_session_discovery).
	_warm_session_discovery "$MATCHES"

	# From here on a watchdog TERM can cut a session lookup short; see
	# publish_sidecar for why it matters whether the deadline came before this.
	WATCHDOG_FIRED_BEFORE_LOOKUPS=0
	if grep -q '^captured$' "${WATCHDOG_FIRED_FILE:-/nonexistent}" 2>/dev/null; then
		WATCHDOG_FIRED_BEFORE_LOOKUPS=1
	fi

	# Process only matched panes (those with a detected tool)
	if [ -n "$MATCHES" ]; then
		local current_target="" current_cwd="" current_tty="" pane_candidates=""
		local current_sess="" current_win="" current_idx=""
		while IFS=$'\t' read -r target tool cpid cargs cwd tty sess win idx; do
			[ -z "$target" ] && continue

			# If pane changed, process the previous pane's candidate list.
			if [ -n "$current_target" ] && [ "$target" != "$current_target" ]; then
				resolve_pane_candidates "$current_target" "$current_cwd" "$current_tty" "$pane_candidates" "$US" "$HAS_ASSOC_CACHE" "$STATE_CACHE_FILE" "$PARTS_FILE" "$current_sess" "$current_win" "$current_idx"
				pane_candidates=""
			fi

			current_target="$target"
			current_cwd="$cwd"
			current_tty="$tty"
			current_sess="$sess"
			current_win="$win"
			current_idx="$idx"
			# Candidate tuples are US-delimited; a literal \x1f inside process args
			# would break parsing, but this is practically unlikely for CLI argv.
			pane_candidates="${pane_candidates}${tool}${US}${cpid}${US}${cargs}"$'\n'
		done < <(printf '%s\n' "$MATCHES")

		# Process final pane candidate list.
		if [ -n "$current_target" ] && [ -n "$pane_candidates" ]; then
			resolve_pane_candidates "$current_target" "$current_cwd" "$current_tty" "$pane_candidates" "$US" "$HAS_ASSOC_CACHE" "$STATE_CACHE_FILE" "$PARTS_FILE" "$current_sess" "$current_win" "$current_idx"
		fi
	fi

	# Keep the established session TSV untouched, then convert the separate
	# five-field relaunch TSV and attach it as an optional sibling key. Older
	# restore scripts read only .sessions and safely ignore .relaunch.
	# Write to a temp file and rename into place so a failed or watchdog-killed jq
	# leaves the previous valid sidecar intact (a bare `>"$OUTPUT_FILE"` truncates
	# it before jq runs, which would lose all saved sessions on a timeout).
	local count=0 relaunch_count=0
	SESSIONS_TMP=$(mktemp "${OUTPUT_FILE}.sessions.tmp.XXXXXX")
	OUTPUT_TMP=$(mktemp "${OUTPUT_FILE}.tmp.XXXXXX")
	if ! sessions_parts_to_json "$PARTS_FILE" | jq --arg ts "$SAVE_TS" '{timestamp: $ts, sessions: .}' >"$SESSIONS_TMP"; then
		rm -f "$SESSIONS_TMP" "$OUTPUT_TMP"
		log "warning: failed to serialize sessions; keeping previous $OUTPUT_FILE"
		return 1
	fi
	if ! jq -Rs --slurpfile envelope "$SESSIONS_TMP" '
		split("\n") | map(select(length > 0) | split("\t") | '"$TSV_DECODE"' |
		{pane:.[0], tool:.[1], cwd:.[2], pid:.[3], cmd:.[4]}) as $relaunch |
		$envelope[0] + {relaunch: $relaunch}
	' "$RELAUNCH_PARTS_FILE" >"$OUTPUT_TMP"; then
		rm -f "$SESSIONS_TMP" "$OUTPUT_TMP"
		log "warning: failed to serialize relaunch entries; keeping previous $OUTPUT_FILE"
		return 1
	fi
	rm -f "$SESSIONS_TMP"
	SESSIONS_TMP=""
	# OUTPUT_TMP stays set on failure so the EXIT trap removes whatever is left.
	publish_sidecar "$OUTPUT_TMP" || return 1
	OUTPUT_TMP=""
	count=$(jq '.sessions | length' "$OUTPUT_FILE")
	relaunch_count=$(jq '.relaunch | length' "$OUTPUT_FILE")

	if [ "$UNRESOLVED_PANES" -gt 0 ]; then
		log "saved $count assistant session(s) to $OUTPUT_FILE ($UNRESOLVED_PANES detected but unresolved)"
	else
		log "saved $count assistant session(s) to $OUTPUT_FILE"
	fi
	[ "$relaunch_count" -gt 0 ] && log "saved $relaunch_count vouched assistant relaunch command(s)"

	# Strip captured pane contents for assistant panes so tmux-resurrect
	# won't restore stale TUI output that the post-restore hook would
	# immediately replace. Non-assistant pane contents are preserved.
	if [ $((count + relaunch_count)) -gt 0 ]; then
		strip_assistant_pane_contents
	fi
}

# Remove assistant pane entries from tmux-resurrect's pane_contents.tar.gz.
# tmux-resurrect stores captured pane text in an archive with entries like:
#   ./pane_contents/pane-{session_name}:{window_index}.{pane_index}
# Our saved JSON uses the same "{session}:{window}.{pane}" target format,
# so the mapping is direct.
#
# Upstream assumption: tmux-resurrect archive layout uses the naming convention
# described above. Verified against tmux-resurrect helpers.sh:pane_contents_file().
strip_assistant_pane_contents() {
	local archive="$RESURRECT_DIR/pane_contents.tar.gz"
	[ -f "$archive" ] || return 0

	# Collect pane targets from saved sessions and vouched relaunches.
	local panes
	panes=$(jq -r '(.sessions // [])[]?.pane, (.relaunch // [])[]?.pane' "$OUTPUT_FILE" 2>/dev/null) || return 0
	[ -z "$panes" ] && return 0

	local tmpdir
	tmpdir=$(mktemp -d) || return 0

	# Extract, remove assistant pane files, re-archive.
	# If any step fails, log a warning and leave the archive untouched.
	if ! (gzip -d <"$archive" | tar xf - -C "$tmpdir") 2>/dev/null; then
		log "warning: failed to extract pane_contents archive, skipping content stripping"
		rm -rf "$tmpdir"
		return 0
	fi

	local removed=0
	while IFS= read -r pane_target; do
		local content_file="$tmpdir/pane_contents/pane-${pane_target}"
		if [ -f "$content_file" ]; then
			rm -f "$content_file"
			removed=$((removed + 1))
		fi
	done < <(printf '%s\n' "$panes")

	if [ "$removed" -gt 0 ]; then
		local archive_tmp
		archive_tmp=$(mktemp "${archive}.tmp.XXXXXX") || archive_tmp=""
		if [ -n "$archive_tmp" ] && tar cf - -C "$tmpdir" ./pane_contents/ | gzip >"$archive_tmp" 2>/dev/null; then
			mv "$archive_tmp" "$archive"
			log "stripped pane contents for $removed assistant pane(s)"
		else
			log "warning: failed to repack pane_contents archive"
			[ -z "$archive_tmp" ] || rm -f "$archive_tmp"
		fi
	fi

	rm -rf "$tmpdir"
}

# One row of the per-pane parts files. Columns are free-form (a cwd or a prompt
# can hold a tab or a newline, and env is JSON), so every column is escaped
# reversibly with no forks: backslash, tab and newline become \\, \t and \n.
# TSV_DECODE is the matching jq expression; readers apply it to every column.
# The state root a session was resolved in, for the tools in state_root_var()
# (lib-replay.sh), printed only when it differs from that tool's default so an
# ordinary setup does not grow an env prefix on every restore. Uses the same
# resolver the session lookup used: the candidate process's own value
# (/proc, Linux/WSL), then the hook's environment, then the default. Copilot
# passes the state dir it already resolved (it also honors --config-dir).
pinned_state_root() {
	local tool="$1" pid="$2" copilot_state_dir="${3:-}" root=""
	case "$tool" in
	copilot) root="${copilot_state_dir%/session-state}" ;;
	codex) root=$(codex_home "$pid") ;;
	opencode) root=$(opencode_data_home "$pid") ;;
	grok) root=$(grok_home "$pid") ;;
	kiro) root=$(kiro_home "$pid") ;;
	vibe) root=$(vibe_home "$pid") ;;
	*) return 0 ;;
	esac
	[ -n "$root" ] || return 0
	[ "$root" = "$(state_root_default "$tool")" ] && return 0
	printf '%s\n' "$root"
}

tsv_row() {
	local tsv_line="" col sep=""
	for col in "$@"; do
		col="${col//\\/\\\\}"
		col="${col//$'\t'/\\t}"
		col="${col//$'\n'/\\n}"
		tsv_line="$tsv_line$sep$col"
		sep=$'\t'
	done
	printf '%s\n' "$tsv_line"
}
TSV_DECODE='map(gsub("\\\\(?<c>[\\\\tn])"; if .c == "n" then "\n" elif .c == "t" then "\t" else "\\" end))'

# The per-pane TSV rows in PARTS_FILE (one session per line, columns in the
# order resolve_pane_candidates and emit_session write them) as a JSON array.
# New columns are appended so the existing indices stay put. Keep this the
# only reader of that shape: the batched path, the compatibility emitter and
# the tests all go through it.
sessions_parts_to_json() {
	jq -Rs '
		split("\n") | map(select(length > 0) | split("\t") | '"$TSV_DECODE"' |
		{pane:.[0], tool:.[1], session_id:.[2], cwd:.[3], pid:.[4], model:.[5], cli_args:.[6],
		 env:(.[7] // "null" | try fromjson catch null), state_root:(.[8] // ""),
		 session_name:(.[9] // ""), window_index:(.[10] // ""), pane_index:(.[11] // ""),
		 cursor_binary:(.[12] // "")})
	' "$1"
}

# Retained for backward compatibility — main() no longer calls this directly
# (batched processing replaced per-pane emit), but external scripts or tests
# may source this file and call emit_session(). It appends the same TSV row
# the batched path writes; read PARTS_FILE back with sessions_parts_to_json.
emit_session() {
	local target="$1" tool="$2" cpid="$3" cargs="$4" cwd="$5"
	local allow_opencode_db="${6:-1}"
	local log_missing="${7:-1}"
	local session_id="" copilot_state_dir=""
	case "$tool" in
	claude) session_id=$(get_claude_session "$cpid" "$cargs" "$cwd" || true) ;;
	cursor) session_id=$(get_cursor_session "$cpid" "$cargs" || true) ;;
	copilot)
		copilot_state_dir=$(copilot_session_state_dir "$cargs" "$cpid")
		session_id=$(get_copilot_session "$cpid" "$cargs" 1 "$copilot_state_dir" || true)
		;;
	opencode) session_id=$(get_opencode_session "$cpid" "$cargs" "$cwd" "$allow_opencode_db" || true) ;;
	codex) session_id=$(get_codex_session "$cpid" "$cargs" "$cwd" || true) ;;
	pi) session_id=$(get_pi_session "$cpid" "$cargs" "$cwd" || true) ;;
	omp) session_id=$(get_omp_session "$cpid" "$cargs" "$cwd" "" || true) ;;
	agy) session_id=$(get_agy_session "$cpid" "$cargs" "$cwd" || true) ;;
	grok) session_id=$(get_grok_session "$cpid" "$cargs" || true) ;;
	rovo) session_id=$(get_rovo_session "$cpid" "$cwd" "$cargs" || true) ;;
	kiro) session_id=$(get_kiro_session "$cpid" "$cargs" || true) ;;
	vibe) session_id=$(get_vibe_session "$cpid" "$cargs" "$cwd" || true) ;;
	esac

	if [ -n "$session_id" ]; then
		# Extract CLI args (flags without binary name and session/resume args)
		local cli_args state_root="" cursor_binary=""
		cli_args=$(extract_cli_args "$tool" "$cargs" "$cpid")
		if [ "$tool" = "cursor" ]; then
			cursor_binary=$(cursor_binary_from_args "$cargs")
		fi
		state_root=$(pinned_state_root "$tool" "$cpid" "$copilot_state_dir")

		# Read enriched fields from state file (if available)
		local state_file="" model="" env_json="null"
		case "$tool" in
		claude) state_file="$STATE_DIR/claude-${cpid}.json" ;;
		cursor) state_file="$STATE_DIR/cursor-${cpid}.json" ;;
		opencode) state_file="$STATE_DIR/opencode-${cpid}.json" ;;
		esac

		if [ -n "$state_file" ] && [ -f "$state_file" ]; then
			model=$(jq -r '.model // empty' "$state_file" 2>/dev/null || true)
			env_json=$(jq -c '.env // null' "$state_file" 2>/dev/null || echo "null")
		fi
		env_json=$(merge_process_env "$cpid" "$env_json")
		if replay_has_exclusions "$tool" env; then
			env_json=$(replay_filter_env "$tool" "$env_json")
		fi

		[ -n "$model" ] || model=$(model_from_args "$cargs")

		if replay_flag_is_dropped "$tool" --model; then model=""; fi

		# This shim only receives the composed target, so recover the parts from
		# it. Splitting from the right is exact — see split_pane_target().
		PANE_TARGET_SESSION="" PANE_TARGET_WINDOW="" PANE_TARGET_INDEX=""
		split_pane_target "$target" || true

		# Same TSV row as the batched resolver; sessions_parts_to_json reads both.
		tsv_row "$target" "$tool" "$session_id" "$cwd" "$cpid" "$model" "$cli_args" "${env_json:-null}" "$state_root" \
			"$PANE_TARGET_SESSION" "$PANE_TARGET_WINDOW" "$PANE_TARGET_INDEX" "$cursor_binary" >>"$PARTS_FILE"
		case "$tool" in
		claude) register_claude_session_id "$session_id" ;;
		codex) register_codex_session_id "$session_id" ;;
		pi) register_pi_session_id "$session_id" ;;
		omp) register_omp_session_id "$session_id" ;;
		esac
		return 0
	else
		handle_sessionless_relaunch "$target" "$tool" "$cpid" "$cargs" "$cwd" "$log_missing"
	fi
}

# Allow sourcing this script without executing main (for unit tests).
# When sourced, only functions and variables are defined.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	main "$@"
fi
