#!/usr/bin/env bash
# Native Rovo hook, PID mapping and launch detection. No real tmux or Rovo.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
export HOME="$SANDBOX" TMUX_RESURRECT_DIR="$SANDBOX/resurrect"
export TMUX_ASSISTANT_RESURRECT_DIR="$SANDBOX/state" TMUX_PANE=%5
mkdir -p "$SANDBOX/bin"
export PATH="$SANDBOX/bin:$PATH"
printf '#!/bin/sh\nexit 0\n' >"$SANDBOX/bin/tmux"
chmod +x "$SANDBOX/bin/tmux"
source "$REPO_DIR/scripts/save-assistant-sessions.sh"
source "$REPO_DIR/test/lib-assert.sh"

SID_A=aaaaaaaa-1111-4111-8111-000000000001
SID_B=bbbbbbbb-2222-4222-8222-000000000002
BIN=/opt/rovo/generations/rovo-202612.18.1-abc/atlassian_cli_rovodev
check_detect() {
	assert_eq "shell: $1" "$2" "$(detect_tool "$1")"
	local actual
	actual=$(printf '%s\n' "$1" | awk -v classify_only=1 -f "$REPO_DIR/scripts/lib-detect.awk")
	assert_eq "awk: $1" "$2" "$actual"
}
check_detect "rovo" rovo
check_detect "/usr/bin/rovo run --restore $SID_A" rovo
check_detect "$BIN run" rovo
check_detect "$BIN run --model auto --yolo" rovo
check_detect "$BIN run --config-override {}" rovo
check_detect "rovo run --model auto tell me something" ""
check_detect "rovo run --yolo tell me something" ""
check_detect "rovo run --web" ""
check_detect "rovo acp" ""
check_detect "rovo auth login" ""
check_detect "rovo serve" ""
check_detect "rovo run do something" ""
check_detect "/tmp/atlassian_cli_rovodev run" ""
check_detect "vim /opt/bin/rovo" ""
assert_eq "no launch flags saved" "" "$(extract_cli_args rovo "rovo run --restore $SID_A --yolo")"

# Let the hook see an intermediate sh process, then the native Rovo binary.
cat >"$SANDBOX/bin/ps" <<'PS'
#!/usr/bin/env bash
case "$*" in
*" -p $OWNER") echo "1 $BIN ${LAUNCH:-run}" ;;
*) echo "$OWNER /bin/sh -c hook" ;;
esac
PS
chmod +x "$SANDBOX/bin/ps"
export BIN
track() {
	printf '{"session_id":"%s","cwd":"/a b","attributes":{"prompt":"private"}}\n' "$2" |
		OWNER="$1" bash "$REPO_DIR/hooks/rovo-session-track.sh"
}
get_process_start_epoch() { echo 1; }
for sid in "$SID_A" "$SID_B"; do
	dir="$HOME/.rovo/sessions/$sid"
	mkdir -p "$dir"
	jq -n --arg cwd '/a b' '{workspace_path:$cwd}' >"$dir/metadata.json"
	echo '{}' >"$dir/session_context.json"
done

LAUNCH='run --model auto tell me something' track 555 "$SID_A"
assert_eq "one-shot with leading options" "" "$(get_rovo_session 555 '/a b')"
LAUNCH='run --web' track 666 "$SID_B"
assert_eq "web mode" "" "$(get_rovo_session 666 '/a b')"
LAUNCH="run --restore $SID_A" track 111 "$SID_A"
track 222 "$SID_B"
assert_eq "same cwd, PID A" "$SID_A" "$(get_rovo_session 111 '/a b')"
assert_eq "same cwd, PID B" "$SID_B" "$(get_rovo_session 222 '/a b')"
assert_eq "no cwd guessing" "" "$(get_rovo_session 333 '/a b')"
assert_eq "wrong workspace" "" "$(get_rovo_session 111 '/other')"
assert_eq "prompt is not stored" "null" "$(jq -j '.attributes' "$STATE_DIR/rovo-111.json")"
track 111 "$SID_B"
assert_eq "session switch replaces mapping" "$SID_B" "$(get_rovo_session 111 '/a b')"
track 333 "../../bad"
assert_eq "invalid id" "" "$(get_rovo_session 333 '/a b')"
track 333 "$SID_A\\n"
assert_eq "hook rejects newlines" "" "$(test -e "$STATE_DIR/rovo-333.json" && echo created)"
printf '{"session_id":"%s"}\n' "$SID_A" "$SID_B" |
	OWNER=333 bash "$REPO_DIR/hooks/rovo-session-track.sh"
assert_eq "hook rejects multiple events" "" "$(test -e "$STATE_DIR/rovo-333.json" && echo created)"
record='{"tool":"rovo","pid":333,"session_id":"%s"}\n'
printf "$record" "$SID_A\\n" >"$STATE_DIR/rovo-333.json"
assert_eq "state rejects newlines" "" "$(get_rovo_session 333 '/a b')"
printf "$record" "$SID_A" "$SID_B" >"$STATE_DIR/rovo-333.json"
assert_eq "state rejects multiple records" "" "$(get_rovo_session 333 '/a b')"
cp "$STATE_DIR/rovo-111.json" "$STATE_DIR/rovo-444.json"
assert_eq "different owner" "" "$(get_rovo_session 444 '/a b')"
assert_eq "skip when the process disappears" "" "$(
	get_process_start_epoch() { :; }
	get_rovo_session 111 '/a b'
)"
assert_eq "skip when the mapping timestamp is unavailable" "" "$(
	_file_mtime_epoch() { return 1; }
	get_rovo_session 111 '/a b'
)"
assert_eq "allow the existing five-second clock skew" "$SID_B" "$(
	_file_mtime_epoch() { echo 100; }
	get_process_start_epoch() { echo 105; }
	get_rovo_session 111 '/a b'
)"
get_process_start_epoch() { echo 4102444800; }
assert_eq "prior process with recycled PID" "" "$(get_rovo_session 111 '/a b')"
get_process_start_epoch() { echo 1; }
case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN*)
	pass "symlink checks skipped where POSIX symlinks are unavailable"
	;;
*)
	for file in "$STATE_DIR/rovo-222.json" "$dir/metadata.json" "$dir/session_context.json" "$dir"; do
		mv "$file" "$file.real"
		ln -s "$file.real" "$file"
		assert_eq "reject symlink to ${file##*/}" "" "$(get_rovo_session 222 '/a b')"
		unlink "$file"
		mv "$file.real" "$file"
	done
	;;
esac
: >"$dir/session_context.json"
assert_eq "unsaved session" "" "$(get_rovo_session 222 '/a b')"

echo "Rovo unit tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
