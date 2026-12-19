#!/usr/bin/env bash
# Rovo event hook. Save only the session identity, never the prompt or transcript.
#
# Two properties matter more than recording anything (see AGENTS.md):
#   - Never block. Rovo may keep the hook's stdin open, so the payload is read
#     with a deadline and stops at the first complete JSON document instead of
#     waiting for EOF.
#   - Never fail. Rovo may disable a hook that exits non-zero, which would stop
#     tracking for the rest of the session. The EXIT trap forces status 0 on
#     every path, including `set -e` aborts.
set -euo pipefail
tmp=""
trap 'rm -f "$tmp"; exit 0' EXIT
[ -n "${TMUX_PANE:-}" ] || exit 0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../scripts/lib-detect.sh"

# Upper bounds on how long and how much this hook reads. The payload is a
# single small JSON envelope; anything beyond these is not a payload we use.
ROVO_HOOK_READ_SECONDS="${ROVO_HOOK_READ_SECONDS:-2}"
ROVO_HOOK_MAX_BYTES=1048576

# Print the first complete JSON document on stdin, or nothing. Stops as soon as
# the buffered lines parse, on EOF, at the deadline, or at the size cap. bash
# 3.2 discards an unterminated line when `read -t` times out, so a payload
# without a trailing newline on a still-open stdin is dropped: fail closed.
read_rovo_payload() {
	local buf="" line rc deadline remaining
	[[ "$ROVO_HOOK_READ_SECONDS" =~ ^[0-9]+$ ]] || ROVO_HOOK_READ_SECONDS=2
	# SECONDS has one-second granularity; +1 keeps at least the full budget.
	deadline=$((SECONDS + ROVO_HOOK_READ_SECONDS + 1))
	while :; do
		remaining=$((deadline - SECONDS))
		[ "$remaining" -gt 0 ] || break
		rc=0
		IFS= read -r -t "$remaining" line || rc=$?
		# rc 0: a full line. Otherwise EOF (1) or timeout (>128); either may
		# leave an unterminated tail in $line on bash >= 4.
		buf="$buf$line"$'\n'
		[ "${#buf}" -le "$ROVO_HOOK_MAX_BYTES" ] || return 0
		# `jq empty` also accepts blank input, so wait for a non-blank byte.
		if [[ "$buf" =~ [^[:space:]] ]] && printf '%s' "$buf" | jq empty >/dev/null 2>&1; then
			printf '%s' "$buf"
			return 0
		fi
		[ "$rc" -eq 0 ] || return 0
	done
}

# A hook command may run under an intermediate sh. Never fall back to an
# unverified parent: several Rovo processes can share one workspace.
pid="$PPID"
args=""
for _ in 1 2 3 4 5; do
	[[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] || exit 0
	read -r parent args < <(ps -o ppid= -o args= -p "$pid" 2>/dev/null) || exit 0
	if [ "$(detect_tool "$args")" = rovo ]; then break; fi
	case "${args%% *}" in
	sh | */sh | bash | */bash | dash | */dash | zsh | */zsh) ;;
	*) exit 0 ;;
	esac
	[[ "$parent" =~ ^[0-9]+$ ]] || exit 0
	pid="$parent"
done
[ "$(detect_tool "$args")" = rovo ] || exit 0

payload=$(read_rovo_payload) || exit 0
[ -n "$payload" ] || exit 0

state_dir=$(assistant_state_dir)
ensure_assistant_state_dir "$state_dir" || exit 0
umask 077
tmp=$(mktemp "$state_dir/.rovo-$pid.XXXXXX") || exit 0
# `-s` + `length == 1` rejects a buffer holding more than one document, e.g.
# two envelopes on one line.
printf '%s' "$payload" | jq -sce --argjson pid "$pid" '
	select(length == 1) | .[0]
	| select(.session_id | strings | length == 36 and test("^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$"))
	| {tool:"rovo",pid:$pid,session_id}' >"$tmp" || exit 0
# Non-fatal: a full disk or a read-only state dir must not disable the hook.
mv -f "$tmp" "$state_dir/rovo-$pid.json" 2>/dev/null || exit 0
tmp=""
