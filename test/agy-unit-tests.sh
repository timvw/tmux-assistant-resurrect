#!/usr/bin/env bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
export TMUX_RESURRECT_DIR="$SANDBOX/resurrect"
export TMUX_ASSISTANT_RESURRECT_DIR="$SANDBOX/state"
mkdir -p "$TMUX_RESURRECT_DIR" "$TMUX_ASSISTANT_RESURRECT_DIR"
source "$REPO_DIR/scripts/save-assistant-sessions.sh"
# Avoid depending on any installed agy version's help output.
_tool_help() { return 0; }
assert_eq() {
    if [ "$2" != "$3" ]; then printf 'FAIL %s: expected [%s], got [%s]\n' "$1" "$2" "$3" >&2; exit 1; fi
    printf 'PASS %s\n' "$1"
}
assert_eq 'native executable' agy "$(detect_tool '/opt/homebrew/bin/agy --model test')"
assert_eq 'no argument false positive' '' "$(detect_tool 'vim /tmp/agy')"
assert_eq 'production awk detector' agy "$(printf '%s\n' '/opt/homebrew/bin/agy --model test' | awk -v classify_only=1 -f "$REPO_DIR/scripts/lib-detect.awk")"
assert_eq 'production awk rejects argument false positives' '' "$(printf '%s\n' 'vim /tmp/agy' | awk -v classify_only=1 -f "$REPO_DIR/scripts/lib-detect.awk")"
assert_eq 'strip selectors, preserve configuration' '--model test --effort high --dangerously-skip-permissions' "$(extract_cli_args agy 'agy --conversation old --continue --new-project --model test --effort high --dangerously-skip-permissions')"
assert_eq 'do not replay initial prompt' '--model test' "$(extract_cli_args agy 'agy --model test --prompt-interactive do some work --dangerously-skip-permissions')"
assert_eq 'do not reuse process log' '--model test' "$(extract_cli_args agy 'agy --log-file=/tmp/old.log --model test')"
assert_eq 'spaced log retains sandbox' '--dangerously-skip-permissions --sandbox --model test' "$(extract_cli_args agy 'agy --dangerously-skip-permissions --log-file=/tmp/My Project/old.log --sandbox --model test')"
assert_eq 'ordinary value does not promote positional prompt' '--model test' "$(extract_cli_args agy 'agy --model test explain --dangerously-skip-permissions')"
assert_eq 'resume alias never swallows a following flag' '--sandbox --model test' "$(extract_cli_args agy 'agy -r --sandbox --model test')"
assert_eq 'resume alias drops only an adjacent uuid' '--sandbox' "$(extract_cli_args agy 'agy --resume 819ede29-d40e-41d8-8e91-e7cd0f8f7ea8 --sandbox')"
python3 "$REPO_DIR/test/agy-unit-tests.py"
