#!/usr/bin/env bash
# Rovo event hook. Save only the session identity, never the prompt or transcript.
set -euo pipefail
[ -n "${TMUX_PANE:-}" ] || exit 0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../scripts/lib-detect.sh"

# A hook command may run under an intermediate sh. Never fall back to an
# unverified parent: several Rovo processes can share one workspace.
pid="$PPID"
for _ in 1 2 3 4 5; do
	[ "$pid" -gt 1 ] || exit 0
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

state_dir=$(assistant_state_dir)
ensure_assistant_state_dir "$state_dir" || exit 0
umask 077
tmp=$(mktemp "$state_dir/.rovo-$pid.XXXXXX") || exit 0
trap 'rm -f "$tmp"' EXIT
jq -sce --argjson pid "$pid" '
	select(length == 1) | .[0]
	| select(.session_id | strings | length == 36 and test("^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$"))
	| {tool:"rovo",pid:$pid,session_id}' >"$tmp" || exit 0
mv -f "$tmp" "$state_dir/rovo-$pid.json"
