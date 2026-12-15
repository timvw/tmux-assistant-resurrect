#!/usr/bin/env bash
# tmux-resurrect restore hook — re-launches assistants with their saved session IDs.
# Reads the sidecar JSON written by save-assistant-sessions.sh.
#
# Called automatically by tmux-resurrect after restore via:
#   set -g @resurrect-hook-post-restore-all '/path/to/restore-assistant-sessions.sh'

set -euo pipefail

# Source shared library (detect_tool, pane_has_assistant, posix_quote,
# split_pane_target, resolve_tmux_pane_id)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-detect.sh
source "$SCRIPT_DIR/lib-detect.sh"
# shellcheck source=lib-replay.sh
source "$SCRIPT_DIR/lib-replay.sh"
# shellcheck source=lib-log.sh
source "$SCRIPT_DIR/lib-log.sh"

# Follow tmux-resurrect's own save-dir resolution (resurrect_data_dir in
# lib-detect.sh) so we read the sidecar from wherever resurrect saved it.
RESURRECT_DIR="$(resurrect_data_dir)"
INPUT_FILE="${RESURRECT_DIR}/assistant-sessions.json"
LOG_FILE="${RESURRECT_DIR}/assistant-restore.log"

# The log contains session ids and reconstructed CLI arguments/environment;
# rotation and log() live in lib-log.sh, shared with the save hook. Keep the
# umask private for everything else this hook creates, too.
umask 077
open_assistant_log "$LOG_FILE" restore

# Best-effort mitigation for boot flows where tmux-continuum restores the
# server before any terminal client has attached. TUI tools that query the
# terminal at startup (OSC 11 background-color for theme detection,
# cursor-shape, hyperlinks, etc.) get a null response if no client is
# attached when the query fires -- tmux silently drops the query because
# there's no client to forward it to. crossterm-based tools cache that null
# response in a OnceLock and never retry, so a single bad startup
# permanently locks the tool to its fallback state for the lifetime of the
# process. Symptom seen in the wild: codex's diff palette permanently dark
# on a light terminal after every reboot, requiring a manual `codex resume`
# to clear. `list-clients` proves a client is attached to the session
# tmux resolves for the given pane at lookup time; it does not prove this
# particular pane is visible or focused, so this is a mitigation for "no
# client at all", not a guarantee that a startup probe gets an answer.
#
# Polls every 100ms, capped at 5s so a session with no client does not hang
# the rest of the restore. In normal boot flows where a kitty/wezterm/etc
# auto-attaches via `tmux new-session -A`, the wait resolves in < 200ms --
# but that first `list-clients` call still takes real time, so a caller must
# not treat a zero-sleep return as proof nothing changed in the pane.
wait_for_session_client() {
	local pane_id="$1" client_wait=0
	while [ "$(tmux list-clients -t "$pane_id" 2>/dev/null | wc -l)" -eq 0 ] && [ $client_wait -lt 50 ]; do
		sleep 0.1
		client_wait=$((client_wait + 1))
	done
	[ $client_wait -lt 50 ]
}

# Echoes the pane's current foreground command, normalized (leading '-'
# stripped for login shells), or nothing if it is not one of the whitelisted
# shells.
pane_shell_name() {
	local pane_id="$1" cmd
	cmd=$(tmux display-message -t "$pane_id" -p '#{pane_current_command}' 2>/dev/null || true)
	# Strip leading '-' from login shells (e.g., -bash -> bash, -zsh -> zsh)
	cmd="${cmd#-}"
	case "$cmd" in
	bash | zsh | fish | sh | dash | ksh | tcsh | csh | nu) printf '%s\n' "$cmd" ;;
	esac
}

# Shared by the launch-prefix check and the typed-line check below.
has_control_chars() {
	case "$1" in
	*[[:cntrl:]]*) return 0 ;;
	esac
	return 1
}

# Sets LAUNCH_PREFIX to the tool's quoted wrapper path, or to nothing when the
# option is unset or its value is rejected. Read from the tmux option only: a
# sidecar must never be able to name an executable.
resolve_launch_prefix() {
	local tool="$1" pane="$2" pane_shell="$3" candidate
	LAUNCH_PREFIX=""
	# $(...) drops trailing newlines, which would hide one from the checks
	# below. The sentinel keeps them; only tmux's own terminator is removed.
	candidate=$(tmux show-option -gqv "@assistant-resurrect-${tool}-launch-prefix" 2>/dev/null && printf x) || true
	candidate="${candidate%x}"
	candidate="${candidate%$'\n'}"
	[ -n "$candidate" ] || return 0
	case "$candidate" in
	/*) ;;
	*) log "launch prefix for $tool in $pane must be an absolute path, using plain command"; return 0 ;;
	esac
	if has_control_chars "$candidate"; then
		log "launch prefix for $tool in $pane contains control characters, using plain command"
		return 0
	fi
	if [[ "$candidate" =~ [[:space:]] ]]; then
		log "launch prefix for $tool in $pane contains whitespace, using plain command"
		return 0
	fi
	# The prefix often lands behind `env` (csh/tcsh, captured or dropped vars,
	# a pinned state root), which reads any word with `=` as an assignment even
	# when quoted: the wrapper would be skipped without an error.
	case "$candidate" in
	*=*) log "launch prefix for $tool in $pane contains '=', using plain command"; return 0 ;;
	esac
	# Quoting cannot be relied on for these two: bash 3.2 mangles the escaped
	# apostrophe posix_quote emits, and fish reads a backslash as an escape
	# inside single quotes. Either leaves the pane at an unbalanced line.
	case "$candidate" in
	*\'* | *\\*) log "launch prefix for $tool in $pane contains a quote or backslash, using plain command"; return 0 ;;
	esac
	# -x alone is also true for a directory, which would pass here and then
	# fail in the pane.
	if [ ! -f "$candidate" ] || [ ! -x "$candidate" ]; then
		log "launch prefix for $tool in $pane is not an executable file, using plain command"
		return 0
	fi
	LAUNCH_PREFIX=$(shell_quote "$pane_shell" "$candidate")
}

if [ ! -f "$INPUT_FILE" ]; then
	log "no saved sessions found at $INPUT_FILE"
	exit 0
fi

# Read resumable sessions and vouched session-less relaunches as one tagged
# stream. The sibling-key schema keeps both upgrade directions safe: old
# restores ignore .relaunch, and new restores treat a missing key as empty.
if ! entries=$(jq -ce '
	if type != "object"
	   or ((.sessions // []) | type) != "array"
	   or ((.relaunch // []) | type) != "array"
	then error("invalid assistant sidecar schema")
	else
	  [ (.sessions // [])[] | if type == "object" then . + {kind: "session"} else . end ]
	  + [ (.relaunch // [])[] | if type == "object" then . + {kind: "relaunch"} else . end ]
	end' "$INPUT_FILE" 2>/dev/null); then
	log "invalid assistant sidecar at $INPUT_FILE, skipping restore"
	exit 0
fi
count=$(printf '%s\n' "$entries" | jq 'length')

if [ "$count" -eq 0 ]; then
	log "no assistant panes to restore"
	exit 0
fi

# shellcheck disable=SC2034 # consumed by the shared replay policy
DROP_FLAGS=$(tmux show-option -gqv @assistant-resurrect-drop-flags 2>/dev/null || true)
# shellcheck disable=SC2034 # consumed by the shared replay policy
DROP_ENV=$(tmux show-option -gqv @assistant-resurrect-drop-env 2>/dev/null || true)

# Per-pane pacing. Both default to the values they replace, so an unset
# configuration restores exactly as before. A machine with tens of assistant
# panes pays these once per pane, which is the dominant cost of a restore once
# the per-session client wait is in play, so they are worth being able to tune.
# Non-negative decimals; anything else falls back to the default rather than
# reaching sleep(1) as a bad argument.
_valid_delay() {
	case "$1" in
		'' | . | *[!0-9.]* | *.*.*) return 1 ;;
	esac
	return 0
}
CLEAR_DELAY=$(tmux show-option -gqv @assistant-resurrect-clear-delay 2>/dev/null || true)
_valid_delay "$CLEAR_DELAY" || CLEAR_DELAY=0.3
LAUNCH_STAGGER=$(tmux show-option -gqv @assistant-resurrect-launch-stagger 2>/dev/null || true)
_valid_delay "$LAUNCH_STAGGER" || LAUNCH_STAGGER=1

# Which flag reopens an Oh My Pi session. `--restore` (omp >= 18.10.x) resumes
# and then goes on with the turn the dead process left unfinished; older builds
# reject it as an unknown flag, so it is used only when the installed omp's
# --help lists it. No help at all (omp not resolvable from the hook's PATH)
# degrades to the plain `--resume` every version accepts.
# `@assistant-resurrect-omp-restore 'off'` keeps `--resume` unconditionally, for
# anyone who does not want interrupted tool calls re-issued unattended.
# Answers in OMP_RESUME_FLAG, a global rather than $(), so the probe result is
# kept: every omp pane shares it, and `omp --help` is not free.
#
# $1 is the PATH the pane is replayed with when @assistant-resurrect-capture-env
# carries one. That PATH, not the hook's, decides which omp the pane runs, so a
# different one is probed on its own and never borrows the hook's answer.
OMP_RESUME_FLAG=""
_OMP_RESTORE_ENABLED=""
_OMP_FLAG_HOOK_PATH=""
_OMP_FLAG_REPLAY_PATH=""
_OMP_FLAG_REPLAY_PATH_KEY=""
# Matched from a variable, not a pipe: `grep -q` closing a pipe early would
# read as "unsupported" under pipefail.
_omp_help_lists_restore() {
	grep -qE -- '(^|[^[:alnum:]-])--restore([^[:alnum:]-]|$)' <<<"$1"
}
_omp_resume_flag() {
	local replay_path="${1:-}" setting help
	OMP_RESUME_FLAG="--resume"
	if [ -z "$_OMP_RESTORE_ENABLED" ]; then
		_OMP_RESTORE_ENABLED=1
		setting=$(tmux show-option -gqv @assistant-resurrect-omp-restore 2>/dev/null || true)
		case "$setting" in
			off | no | false | 0) _OMP_RESTORE_ENABLED=0 ;;
		esac
	fi
	[ "$_OMP_RESTORE_ENABLED" -eq 1 ] || return 0

	if [ -n "$replay_path" ] && [ "$replay_path" != "$PATH" ]; then
		if [ -z "$_OMP_FLAG_REPLAY_PATH" ] || [ "$replay_path" != "$_OMP_FLAG_REPLAY_PATH_KEY" ]; then
			_OMP_FLAG_REPLAY_PATH_KEY="$replay_path"
			_OMP_FLAG_REPLAY_PATH="--resume"
			help=$(env PATH="$replay_path" omp --help 2>/dev/null) || help=""
			if _omp_help_lists_restore "$help"; then
				_OMP_FLAG_REPLAY_PATH="--restore"
			fi
		fi
		OMP_RESUME_FLAG="$_OMP_FLAG_REPLAY_PATH"
		return 0
	fi

	if [ -z "$_OMP_FLAG_HOOK_PATH" ]; then
		_OMP_FLAG_HOOK_PATH="--resume"
		help=$(_tool_help omp)
		if _omp_help_lists_restore "$help"; then
			_OMP_FLAG_HOOK_PATH="--restore"
		fi
	fi
	OMP_RESUME_FLAG="$_OMP_FLAG_HOOK_PATH"
	return 0
}

# Wait for panes to be fully initialized after resurrect restore
sleep 2

log "restoring $count assistant pane(s)..."

# Use a temp file to avoid subshell variable scoping issues with pipes
tmpfile=$(mktemp)
trap 'rm -f "$tmpfile"' EXIT INT TERM
printf '%s\n' "$entries" | jq -c '.[]' >"$tmpfile"

restored=0
entry_number=0
claimed_panes="|"
# Sessions that have already paid the client wait below (same delimited-string
# idiom as claimed_panes, for bash 3.2): a later pane in an already-waited
# session skips straight to replay.
waited_sessions="|"
while read -r entry; do
	entry_number=$((entry_number + 1))
	# Treat the sidecar as untrusted input. Besides preventing surprising jq
	# coercions, validating each entry here means one corrupt entry cannot abort
	# restoration of all the valid panes after it.
	if ! printf '%s\n' "$entry" | jq -e '
		def optional_string($k): (has($k) | not) or .[$k] == null or (.[$k] | type) == "string";
		type == "object"
		and (.pane | type) == "string"
		and (.tool | type) == "string"
		and (.kind == "session" or .kind == "relaunch")
		and optional_string("cwd")
		and optional_string("cli_args")
		and optional_string("model")
		and optional_string("copilot_home")
		and optional_string("state_root")
		and optional_string("cursor_binary")
		and optional_string("session_name")
		and optional_string("window_index")
		and optional_string("pane_index")
		and ((has("env") | not) or .env == null or (.env | type) == "object")
		and (if .kind == "session" then (.session_id | type) == "string"
		     else (.cmd | type) == "string" end)' >/dev/null 2>&1; then
		log "malformed sidecar entry $entry_number, skipping"
		continue
	fi
	# Everything below is typed into the pane with send-keys, and quoting does
	# not protect control characters there: they reach the line editor as
	# keystrokes, where a CR submits the rest as a separate command and ^C or
	# ^U discards the opening quote. No shell can quote that portably, so an
	# entry carrying one in any value or key (a cwd from #{pane_current_path},
	# a captured env value, ...) is not replayed. Tab and newline in cli_args
	# are exempt: restore word-splits that field, so they never reach the pane.
	if printf '%s\n' "$entry" | jq -e '
		def has_ctl: test("[[:cntrl:]]");
		(del(.cli_args) | [.. | (strings, (objects | keys[]))] | any(has_ctl))
		or ((.cli_args // "") | gsub("[\t\n]"; "") | has_ctl)' >/dev/null 2>&1; then
		log "sidecar entry $entry_number contains control characters, skipping"
		continue
	fi

	pane=$(printf '%s\n' "$entry" | jq -r '.pane')
	tool=$(printf '%s\n' "$entry" | jq -r '.tool')
	case "$tool" in
	claude | cursor | copilot | opencode | codex | pi | yapl | omp | grok | agy | kiro | vibe) ;;
	*) log "unknown tool $tool in $pane, skipping"; continue ;;
	esac
	replay_load_tool_policy "$tool"
	kind=$(printf '%s\n' "$entry" | jq -r '.kind')
	session_id=$(printf '%s\n' "$entry" | jq -r '.session_id // empty')
	relaunch_cmd=$(printf '%s\n' "$entry" | jq -r '.cmd // empty')
	cwd=$(printf '%s\n' "$entry" | jq -r '.cwd // empty')
	cli_args=$(printf '%s\n' "$entry" | jq -r '.cli_args // empty')
	# A native Windows jq writes each newline inside the value as CRLF. The
	# entry check above rejected any CR in the saved cli_args, so every CR here
	# came from that translation; left in, it would be typed into the pane.
	cli_args="${cli_args//$'\r'/}"
	# The save path stops writing credential flags into the sidecar, but files
	# written before that are still on disk and are read verbatim here. Without
	# this the old value would be replayed into the pane and copied into the
	# restore log, so the save-side fix alone would not close the leak.
	cli_args=$(strip_credential_flags "$cli_args" "saved $tool cli_args")
	cli_args=$(replay_filter_cli_args "$tool" "$cli_args")
	# Sidecars saved before a bare `--` ended the replayable options still
	# carry it. Restore appends its own flags after cli_args, so replaying it
	# would hand them to the assistant as prompt text and start a new session.
	case " $cli_args " in
	*" -- "*)
		_kept=""
		reglob=""
		case "$-" in *f*) ;; *) reglob=1 ;; esac
		set -f
		for _arg in $cli_args; do
			[ "$_arg" = "--" ] && break
			_kept="${_kept:+$_kept }$_arg"
		done
		[ -n "$reglob" ] && set +f
		cli_args="$_kept"
		;;
	esac
	model=$(printf '%s\n' "$entry" | jq -r '.model // empty')
	env_json=$(printf '%s\n' "$entry" | jq -c '.env // {}')
	env_json=$(replay_filter_env "$tool" "$env_json")
	drop_env_names=$(replay_drop_names "$tool" env)
	# The state root the session was found in (see state_root_var in
	# lib-replay.sh). Sidecars written before `state_root` existed carry
	# Copilot's as `copilot_home`; an explicit empty `state_root` means the
	# default root and must not fall back to it.
	state_root_name=$(state_root_var "$tool")
	state_root=""
	if [ -n "$state_root_name" ]; then
		state_root=$(printf '%s\n' "$entry" | jq -r --arg tool "$tool" '
			if has("state_root") then (.state_root // "")
			elif $tool == "copilot" then (.copilot_home // "")
			else "" end')
	fi
	if [ -n "$state_root" ] && ! state_root_pinned "$tool"; then
		log "not pinning $state_root_name for $tool in $pane (pin-state-root off); the pane's environment decides"
		state_root=""
	fi
	if [ -n "$state_root" ]; then
		# Dropping the variable unsets it for the resumed command, which points
		# the tool at its default root and so at a different (or no) session.
		case " $drop_env_names " in
		*" $state_root_name "*)
			log "cannot drop $state_root_name required for the saved session in $pane, skipping"
			continue
			;;
		esac
	fi
	cursor_binary=$(printf '%s\n' "$entry" | jq -r '.cursor_binary // empty')

	if [ "$kind" = "session" ]; then
		if [ -z "$session_id" ] || [ "${#session_id}" -gt 256 ] ||
			! [[ "$session_id" =~ ^[A-Za-z0-9_][A-Za-z0-9._:/+=-]*$ ]]; then
			log "invalid or empty session id for $tool in $pane, skipping"
			continue
		fi
	fi

	# Resolve the saved pane to a live tmux pane id (%N), which every tmux
	# command below then targets. The saved "session:window.pane" string is a
	# display label, NOT a usable tmux target: session names may contain ':'
	# and '.' (tmux 3.7+ keeps them; 3.4-3.6 rewrote them to '_'), and both are
	# reserved by the target grammar. See resolve_tmux_pane_id() in
	# lib-detect.sh for why neither `-t name` nor `-t =name` can be trusted.
	#
	# Prefer the saved components; fall back to splitting the label for
	# sidecars written before those fields existed (the file is a cache
	# regenerated on every save, so the only path that hits this is
	# save -> upgrade -> restore).
	tmux_session=$(printf '%s\n' "$entry" | jq -r '.session_name // empty')
	window_index=$(printf '%s\n' "$entry" | jq -r '.window_index // empty')
	pane_index=$(printf '%s\n' "$entry" | jq -r '.pane_index // empty')
	if [ -z "$tmux_session" ] || [ -z "$window_index" ] || [ -z "$pane_index" ]; then
		if ! split_pane_target "$pane"; then
			log "malformed pane target '$pane', skipping"
			continue
		fi
		tmux_session="$PANE_TARGET_SESSION"
		window_index="$PANE_TARGET_WINDOW"
		pane_index="$PANE_TARGET_INDEX"
	fi

	pane_id=$(resolve_tmux_pane_id "$tmux_session" "$window_index" "$pane_index" || true)
	if [ -z "$pane_id" ]; then
		log "pane $pane does not exist (session '$tmux_session', window $window_index, pane $pane_index), skipping"
		continue
	fi
	case "$claimed_panes" in
	*"|${pane_id}|"*)
		log "duplicate sidecar entry for pane $pane, skipping"
		continue
		;;
	esac

	# Used below to key the once-per-session client wait. Validated against
	# "$" + digits before being trusted as a cache key: a name can contain
	# '|', the delimiter this cache and the existing claimed_panes both use,
	# and an ordinary name can also collide with another session's real id,
	# so anything else is treated as unresolvable and the pane below falls
	# through to its own uncached wait rather than a name-shaped key.
	tmux_session_id=$(tmux display-message -t "$pane_id" -p '#{session_id}' 2>/dev/null || true)
	[[ "$tmux_session_id" =~ ^\$[0-9]+$ ]] || tmux_session_id=""

	# Guard 1: skip if the pane is not running a shell.
	# After tmux-resurrect restore, panes should be running a shell (bash, zsh,
	# etc.). If something else is running (e.g., the user manually started vim,
	# or @resurrect-processes restored a non-assistant program), injecting
	# send-keys would feed commands into the wrong program.
	pane_cmd=$(pane_shell_name "$pane_id")
	if [ -z "$pane_cmd" ]; then
		reported_cmd=$(tmux display-message -t "$pane_id" -p '#{pane_current_command}' 2>/dev/null || true)
		log "pane $pane is running '${reported_cmd#-}' (not a shell), skipping"
		continue
	fi

	# Guard 2: skip if the pane already has a running assistant (e.g., if
	# @resurrect-processes launched it, or user restarted manually).
	# Uses the same full tree walk + detect_tool() as the save script to
	# catch exec-replaced shells, wrappers (npx, env, direnv), and deep
	# process chains.
	pane_shell_pid=$(tmux display-message -t "$pane_id" -p '#{pane_pid}' 2>/dev/null || true)
	if [ -n "$pane_shell_pid" ]; then
		existing=$(pane_has_assistant "$pane_shell_pid" || true)
		if [ -n "$existing" ]; then
			log "pane $pane already has a running assistant (pid $existing), skipping"
			continue
		fi
	fi

	# Build env prefix: only restore user-configured vars from
	# @assistant-resurrect-capture-env. Exclude built-in vars (tmux_pane, shell)
	# which would be stale or already present in the shell environment.
	# redacted_env_prefix and redacted_nu_env mirror env_prefix and nu_env for log
	# output, with captured values replaced by *** so credentials never reach the
	# restore log. They are kept in each shell's own dialect rather than sharing
	# one string: the log is read as a record of what was sent, so rendering a
	# POSIX VAR=*** inside a Nushell `with-env { }` block would misreport it.
	# Only user-captured values are masked. Plugin-derived values such as
	# the saved state root are paths, not secrets, and stay readable — they are the whole
	# reason to consult this log when a restore lands on the wrong state root.
	env_prefix=""
	nu_env=""
	redacted_env_prefix=""
	redacted_nu_env=""
	replay_path=""
	if [ -n "$env_json" ] && [ "$env_json" != "null" ] && [ "$env_json" != "{}" ]; then
		capture_env=$(tmux show-option -gqv @assistant-resurrect-capture-env 2>/dev/null || true)
		reglob=""
		case "$-" in *f*) ;; *) reglob=1 ;; esac
		set -f
		for var in $capture_env; do
			# Validate var name to prevent shell injection via crafted tmux option
			if ! [[ "$var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
				log "skipping invalid env var name: $var"
				continue
			fi
			# A saved state root is authoritative and is appended below.
			# Avoid duplicate Nushell record keys when users also capture it.
			if [ -n "$state_root" ] && [ "$var" = "$state_root_name" ]; then
				continue
			fi
			val=$(printf '%s\n' "$env_json" | jq -r --arg k "$var" '.[$k] // empty')
			if [ -n "$val" ]; then
				# The executable the pane resolves, when PATH is replayed.
				[ "$var" != "PATH" ] || replay_path="$val"
				env_prefix="${env_prefix}${var}=$(shell_quote "$pane_cmd" "$val") "
				nu_env="${nu_env}${var}: $(shell_quote "$pane_cmd" "$val"), "
				redacted_env_prefix="${redacted_env_prefix}${var}=*** "
				redacted_nu_env="${redacted_nu_env}${var}: ***, "
			fi
		done
		[ -n "$reglob" ] && set +f
	fi

	resume_cmd=""
	if [ "$kind" = "relaunch" ]; then
		# Shape and hazard hints are intentionally absent here. The only gate is
		# exact membership in the current user-owned voucher, and the returned
		# command is rebuilt from that matching voucher line rather than from
		# sidecar bytes.
		relaunch_enabled=$(tmux show-option -gqv @assistant-resurrect-relaunch 2>/dev/null || true)
		relaunch_enabled="${relaunch_enabled:-on}"
		case "$relaunch_enabled" in
		on | yes | true | 1) ;;
		*)
			log "relaunch disabled for $tool in $pane, skipping"
			continue
			;;
		esac
		if [ -z "$relaunch_cmd" ]; then
			log "empty relaunch cmd for $tool in $pane, skipping"
			continue
		fi
		resume_cmd=$(relaunch_command_from_voucher "$tool" "$relaunch_cmd" "$pane_cmd") || {
			log "relaunch cmd not vouched for $tool in $pane: $relaunch_cmd"
			continue
		}
	else
		# Build the resume command for each tool. Quote for the actual pane shell;
		# csh/tcsh expand `!` even inside POSIX single quotes.
		safe_sid=$(shell_quote "$pane_cmd" "$session_id")

		# Quote cli_args tokens and disable glob expansion while splitting, so
		# args like "claude-opus-4-6[1m]" are treated literally.
		safe_cli_args=""
		cli_has_model=0
		if [ -n "$cli_args" ]; then
			reglob=""
			case "$-" in *f*) ;; *) reglob=1 ;; esac
			set -f
			for _arg in $cli_args; do
				safe_cli_args="${safe_cli_args} $(shell_quote "$pane_cmd" "$_arg")"
				case "$_arg" in --model | --model=*) cli_has_model=1 ;; esac
			done
			[ -n "$reglob" ] && set +f
		fi

		# Add --model from the sidecar model field if not already in cli_args.
		# Only for Claude — OpenCode and Codex don't support --model.
		safe_model_arg=""
		if [ -n "$model" ] && [ "$tool" = "claude" ] && ! replay_flag_is_dropped "$tool" --model; then
			if [ "${cli_has_model:-0}" -eq 0 ]; then
				safe_model_arg=" --model $(shell_quote "$pane_cmd" "$model")"
			fi
		fi

		case "$tool" in
	claude)
		if [ -n "$safe_cli_args" ] || [ -n "$safe_model_arg" ]; then
			resume_cmd="command claude${safe_cli_args}${safe_model_arg} --resume ${safe_sid}"
		else
			resume_cmd="command claude --resume ${safe_sid}"
		fi
		;;
	cursor)
		# Replay the executable actually observed at save time. Older sidecars
		# predate this field and use Cursor's compatibility executable name.
		case "$cursor_binary" in
		agent) cursor_cmd="agent" ;;
		*) cursor_cmd="cursor-agent" ;;
		esac
		if [ -n "$safe_cli_args" ]; then
			resume_cmd="command ${cursor_cmd}${safe_cli_args} --resume ${safe_sid}"
		else
			resume_cmd="command ${cursor_cmd} --resume ${safe_sid}"
		fi
		;;
	copilot)
		copilot_cmd="command copilot"
		if [ -n "$safe_cli_args" ]; then
			resume_cmd="${copilot_cmd}${safe_cli_args} --resume=${safe_sid}"
		else
			resume_cmd="${copilot_cmd} --resume=${safe_sid}"
		fi
		;;
	opencode)
		if [ -n "$safe_cli_args" ]; then
			resume_cmd="command opencode${safe_cli_args} -s ${safe_sid}"
		else
			resume_cmd="command opencode -s ${safe_sid}"
		fi
		;;
	codex)
		if [ -n "$safe_cli_args" ]; then
			resume_cmd="command codex${safe_cli_args} resume ${safe_sid}"
		else
			resume_cmd="command codex resume ${safe_sid}"
		fi
		;;
	pi)
		if [ -n "$safe_cli_args" ]; then
			resume_cmd="command pi${safe_cli_args} --session ${safe_sid}"
		else
			resume_cmd="command pi --session ${safe_sid}"
		fi
		;;
	yapl)
		if [ -n "$safe_cli_args" ]; then
			resume_cmd="command yapl${safe_cli_args} --resume ${safe_sid}"
		else
			resume_cmd="command yapl --resume ${safe_sid}"
		fi
		;;
	omp)
		# --restore is --resume plus "go on with what the dead process left
		# unfinished": a turn cut off by a reboot/SIGKILL is replayed instead of
		# being left aborted, which is the whole point of restoring the pane.
		# Only an omp that lists the flag gets it (see _omp_resume_flag): an
		# older one hard-fails on it and the pane would not come back at all.
		# It also refuses the launch-only selectors and non-interactive modes,
		# so fall back to --resume when the saved argv carries one (a replayed
		# --continue would also re-pick a different session than the id we
		# saved). Current saves strip most of these; sidecars written before
		# that still carry them.
		_omp_resume_flag "$replay_path"
		omp_resume_flag="$OMP_RESUME_FLAG"
		case " ${cli_args} " in
			*" --continue "* | *" -c "* | *" --fork "* | *" --fork="* | \
			*" --goal "* | *" --goal="* | *" --no-session "* | \
			*" --from-claude "* | *" --from-codex "* | \
			*" --print "* | *" -p "* | *" --mode "* | *" --mode="*) omp_resume_flag="--resume" ;;
		esac
		if [ -n "$safe_cli_args" ]; then
			resume_cmd="command omp${safe_cli_args} ${omp_resume_flag} ${safe_sid}"
		else
			resume_cmd="command omp ${omp_resume_flag} ${safe_sid}"
		fi
		;;
	agy)
		resume_cmd="command agy${safe_cli_args} --conversation ${safe_sid}"
		;;
	grok)
		# Deliberately ignore cli_args for grok. Resuming reloads the
		# session's own model/agent/context from disk, and grok's prompt is a
		# positional argument — replaying captured args risks re-submitting a
		# stale prompt into the resumed session. A clean `grok --resume <id>`
		# is the correct restore. The generic cwd `cd` below still runs first,
		# which also lets grok locate the (cwd-scoped) session directory.
		resume_cmd="command grok --resume ${safe_sid}"
		;;
	kiro)
		# Like grok, ignore cli_args: the session file carries its own agent
		# and model, and `kiro-cli chat` takes the prompt as a positional, so
		# replaying captured argv risks re-submitting a stale prompt. The
		# generic cwd `cd` below still runs first.
		resume_cmd="command kiro-cli chat --resume-id ${safe_sid}"
		;;
	vibe)
		# Like grok and kiro, ignore cli_args: the session pins its model,
		# agent and approval policy on disk and resume keeps them, while
		# vibe's --model is documented "new sessions only", so replaying flags
		# beside --resume is at best noise. `--resume <id>` resolves by ID
		# regardless of folder; the generic cwd `cd` below still runs first.
		resume_cmd="command vibe --resume ${safe_sid}"
		;;
	*)
		log "unknown tool '$tool' for pane $pane, skipping"
		continue
		;;
	esac
	fi
	# Session resumes only: a vouched relaunch stays the exact vouched command.
	if [ "$kind" = "session" ]; then
		resolve_launch_prefix "$tool" "$pane" "$pane_cmd"
		if [ -n "$LAUNCH_PREFIX" ]; then
			resume_cmd="$LAUNCH_PREFIX ${resume_cmd#command }"
		fi
	fi

	# Pin the saved state root, for every tool listed in state_root_var. Not
	# masked: it is a path save derived itself, not user-supplied credential
	# material, and it is the first thing to check when a restore lands on the
	# wrong root.
	if [ "$kind" = "session" ] && [ -n "$state_root" ]; then
		env_prefix="${env_prefix}${state_root_name}=$(shell_quote "$pane_cmd" "$state_root") "
		nu_env="${nu_env}${state_root_name}: $(shell_quote "$pane_cmd" "$state_root"), "
		redacted_env_prefix="${redacted_env_prefix}${state_root_name}=$(shell_quote "$pane_cmd" "$state_root") "
		redacted_nu_env="${redacted_nu_env}${state_root_name}: $(shell_quote "$pane_cmd" "$state_root"), "
	fi

	# csh/tcsh have no `command` builtin, so the POSIX form below cannot be used
	# there even when no env vars were captured. macOS happens to ship
	# /usr/bin/command as an external script, which hides the breakage; on Linux
	# the line dies with "command: Command not found." and the pane is left at a
	# shell. `env` is the wrapper this script already uses whenever captured env
	# vars exist, so force those shells through it unconditionally.
	#
	# `env` alone is not the alias-bypass that `command` is: csh applies alias
	# substitution to the first word, so a user's `alias env ...` intercepts the
	# restore. A leading backslash suppresses that lookup and is the closest csh
	# equivalent of `command`. It does not disturb the assignments that follow.
	#
	# These are variables rather than a separate case arm so csh/tcsh keep
	# sharing every other transformation applied below.
	env_unset_args=""
	for var in $drop_env_names; do
		env_unset_args="$env_unset_args -u $(shell_quote "$pane_cmd" "$var")"
	done
	force_env=0
	[ -z "$env_unset_args" ] || force_env=1
	env_launcher="env"
	case "$pane_cmd" in
	csh | tcsh)
		force_env=1
		env_launcher='\env'
		;;
	esac

	# Bypass aliases/functions without relying on POSIX assignment-prefix syntax,
	# which csh/tcsh reject. Nushell uses `^` for an external command and
	# `with-env` for scoped environment changes.
	# Build log_cmd in parallel with the env-values redacted to VAR=***, so
	# captured credentials never leak into the restore log.
	log_cmd="$resume_cmd"
	case "$pane_cmd" in
	nu)
		if [ -n "$env_unset_args" ]; then
			resume_cmd="^env${env_unset_args} ${resume_cmd#command }"
		else
			resume_cmd="^${resume_cmd#command }"
		fi
		log_cmd="$resume_cmd"
		if [ -n "$nu_env" ]; then
			nu_env="${nu_env%, }"
			resume_cmd="with-env { ${nu_env} } { ${resume_cmd} }"
		fi
		if [ -n "$redacted_nu_env" ]; then
			log_cmd="with-env { ${redacted_nu_env%, } } { ${log_cmd} }"
		elif [ -n "$nu_env" ]; then
			log_cmd="$resume_cmd"
		fi
		;;
	*)
		if [ -n "$env_prefix" ] || [ "$force_env" -eq 1 ]; then
			resume_cmd="${env_launcher}${env_unset_args} ${env_prefix}${resume_cmd#command }"
		fi
		if [ -n "$redacted_env_prefix" ]; then
			# Mirror whatever launcher the resume line above used, so the log
			# keeps describing the command that was actually sent rather than a
			# plain `env` the csh/tcsh panes never received.
			log_cmd="${env_launcher}${env_unset_args} ${redacted_env_prefix}${log_cmd#command }"
		elif [ -n "$env_prefix" ] || [ "$force_env" -eq 1 ]; then
			# force_env covers shells that are routed through `env` even with no
			# captured vars; without it the log would keep the untransformed
			# command and advertise a form that was never sent to the pane.
			log_cmd="$resume_cmd"
		fi
		;;
	esac

	# Resolve the working directory before touching the pane. A stale saved cwd
	# must not leave the user with a cleared shell or resume into the wrong
	# project. `&&` also covers the small disappearance/permission race between
	# this check and execution in the pane.
	if [ -n "$cwd" ] && [ "$cwd" != "null" ]; then
		if [ ! -d "$cwd" ]; then
			log "saved cwd for $tool in $pane no longer exists, skipping"
			continue
		fi
		safe_cwd=$(shell_quote "$pane_cmd" "$cwd")
		case "$pane_cmd" in
		nu)
			# Nushell sequences statements with `;`; POSIX-style `&&` is not
			# accepted by current Nushell releases. A failed `cd` is a shell
			# error, so the following external command is not evaluated.
			full_cmd="cd ${safe_cwd}; ${resume_cmd}"
			;;
		*) full_cmd="cd ${safe_cwd} && ${resume_cmd}" ;;
		esac
	else
		full_cmd="$resume_cmd"
	fi

	# A timed-out wait consumes the session's budget too; later panes do not
	# retry.
	wait_invoked=0
	if [ -n "$tmux_session_id" ]; then
		case "$waited_sessions" in
		*"|${tmux_session_id}|"*) ;;
		*)
			waited_sessions="${waited_sessions}${tmux_session_id}|"
			wait_invoked=1
			wait_for_session_client "$pane_id" ||
				log "no client attached to session '$tmux_session' after 5s; replaying anyway (TUI startup queries may miss responses)"
			;;
		esac
	else
		wait_invoked=1
		wait_for_session_client "$pane_id" ||
			log "no client attached to session '$tmux_session' after 5s; replaying anyway (TUI startup queries may miss responses)"
	fi

	# After any invoked wait, re-check shell identity and assistant presence:
	# the command was built for the shell observed before waiting.
	if [ "$wait_invoked" -eq 1 ]; then
		# The wait also separates cwd validation from clearing the pane. Keep
		# a pane untouched if its saved project disappeared during that wait;
		# the command's cd guard still covers a later execution-time race.
		if [ -n "$cwd" ] && [ "$cwd" != "null" ] && [ ! -d "$cwd" ]; then
			log "saved cwd for $tool in $pane no longer exists, skipping"
			continue
		fi
		recheck_cmd=$(pane_shell_name "$pane_id")
		if [ -z "$recheck_cmd" ] || [ "$recheck_cmd" != "$pane_cmd" ]; then
			log "pane $pane changed while waiting for a client, skipping"
			continue
		fi
		pane_shell_pid=$(tmux display-message -t "$pane_id" -p '#{pane_pid}' 2>/dev/null || true)
		if [ -n "$pane_shell_pid" ]; then
			existing=$(pane_has_assistant "$pane_shell_pid" || true)
			if [ -n "$existing" ]; then
				log "pane $pane already has a running assistant (pid $existing), skipping"
				continue
			fi
		fi
	fi

	# Last line of defence for the entry check above: whatever produced it
	# (another field, a platform's jq output), a control character in the
	# typed line would reach the pane's line editor as a keystroke.
	if has_control_chars "$full_cmd"; then
		log "replay command for $tool in $pane contains control characters, skipping"
		continue
	fi

	if [ "$kind" = "relaunch" ]; then
		log "relaunching $tool in $pane (cmd: $log_cmd)"
	else
		log "restoring $tool in $pane (session: $session_id, cmd: $log_cmd)"
	fi

	# Clear the pane before launching: tmux-resurrect may have restored old
	# pane contents (captured terminal text from the previous session). Without
	# clearing, TUI tools like Claude show stale output above the new instance.
	# Uses tmux clear-history to wipe scrollback, then sends 'clear' to reset
	# the visible area.
	if ! tmux send-keys -t "$pane_id" "clear" Enter 2>/dev/null ||
		! tmux clear-history -t "$pane_id" 2>/dev/null; then
		log "pane $pane disappeared while clearing, skipping"
		continue
	fi
	sleep "$CLEAR_DELAY"

	if ! tmux send-keys -t "$pane_id" "$full_cmd" Enter 2>/dev/null; then
		log "pane $pane disappeared before replay, skipping"
		continue
	fi
	claimed_panes="${claimed_panes}${pane_id}|"

	restored=$((restored + 1))

	# Stagger launches to avoid overwhelming the system
	sleep "$LAUNCH_STAGGER"
done <"$tmpfile"

rm -f "$tmpfile"

log "restored $restored of $count assistant pane(s)"
