#!/usr/bin/env bash
# Focused regression tests for hook/plugin installation and helper hardening.

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d)
trap 'rm -rf -- "$TEST_ROOT"' EXIT
UNDER_TEST="${BASH:-bash}"

passes=0
failures=0
skips=0

pass() {
    printf 'PASS: %s\n' "$1"
    passes=$((passes + 1))
}

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    failures=$((failures + 1))
}

skip() {
    printf 'SKIP: %s\n' "$1"
    skips=$((skips + 1))
}

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$actual" = "$expected" ]; then
        pass "$label"
    else
        fail "$label (expected '$expected', got '$actual')"
    fi
}

assert_file_mode() {
    local label="$1" expected="$2" path="$3" actual
    actual=$(stat -f 'mode:%p' "$path" 2>/dev/null || true)
    case "$actual" in
        mode:*) actual=${actual#mode:} ;;
        *) actual="" ;;
    esac
    case "$actual" in
        '' | *[!0-7]*) actual="" ;;
        *)
            if [ "${#actual}" -ge 4 ]; then
                actual=${actual#"${actual%????}"}
                actual="${actual#0}"
            else
                actual=""
            fi
            ;;
    esac
    case "$actual" in
        '') actual=$(stat -c '%a' "$path" 2>/dev/null || true) ;;
    esac
    assert_eq "$label" "$expected" "$actual"
}

# Owner-none modes make the old %Mp%Lp concatenation ambiguous on BSD stat
# (2060 became 260), so pin the parser separately from writable JSON fixtures.
MODE_PROBE="$TEST_ROOT/mode-probe"
printf 'mode probe\n' > "$MODE_PROBE"
chmod 2060 "$MODE_PROBE"
assert_file_mode "BSD/GNU mode parser retains low owner bits and setgid" 2060 "$MODE_PROBE"

# Stub only the tmux calls made by the entrypoint and hook. All arguments are
# recorded one per line so hook command values remain inspectable.
FAKE_BIN="$TEST_ROOT/bin"
mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/tmux" <<'TMUX'
#!/usr/bin/env bash
if [ "${1:-}" = "show-option" ]; then
    case "$*" in
        *'@assistant-resurrect-opencode') printf '%s' "${FAKE_OPENCODE_OPTION:-}"; exit 0 ;;
        *'@assistant-resurrect-claude') printf '%s' "${FAKE_CLAUDE_OPTION:-}"; exit 0 ;;
        *'@assistant-resurrect-cursor') printf '%s' "${FAKE_CURSOR_OPTION:-}"; exit 0 ;;
    esac
    printf '%s' "${FAKE_TMUX_OPTION:-}"
    exit 0
fi
if [ "${1:-}" = "set-option" ]; then
    printf '%s\n' "$*" >>"$TMUX_CALLS"
fi
TMUX
chmod +x "$FAKE_BIN/tmux"

# Never inspect an installed CLI or the developer's OpenCode configuration.
# Version probes are independent from the API exercised by the Node tests below.
cat >"$FAKE_BIN/opencode" <<'OPENCODE'
#!/usr/bin/env bash
if [ "$*" != '--version' ]; then exit 1; fi
if [ -n "${OPENCODE_PROBES:-}" ]; then printf 'probe\n' >>"$OPENCODE_PROBES"; fi
printf '%s\n' "${FAKE_OPENCODE_VERSION-1.18.34}"
exit "${FAKE_OPENCODE_STATUS:-0}"
OPENCODE
chmod +x "$FAKE_BIN/opencode"

# The entrypoint must generate executable hook commands even when its checkout
# path contains a single quote, and new config files should be private.
QUOTED_PLUGIN="$TEST_ROOT/plugin's copy"
ln -s "$ROOT_DIR" "$QUOTED_PLUGIN"
INSTALL_HOME="$TEST_ROOT/install-home"
TMUX_CALLS="$TEST_ROOT/tmux-calls"
export TMUX_CALLS
HOME="$INSTALL_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$QUOTED_PLUGIN/tmux-assistant-resurrect.tmux"
track_cmd=$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$INSTALL_HOME/.claude/settings.json")
if "$UNDER_TEST" -n -c "$track_cmd" && printf '{}' | HOME="$INSTALL_HOME" PATH="$FAKE_BIN:$PATH" "$UNDER_TEST" -c "$track_cmd"; then
    pass "quoted checkout path produces an executable Claude hook command"
else
    fail "quoted checkout path produces an executable Claude hook command"
fi
assert_file_mode "new Claude settings are private" 600 "$INSTALL_HOME/.claude/settings.json"

cursor_track_cmd=$(jq -r '.hooks.sessionStart[0].command' "$INSTALL_HOME/.cursor/hooks.json")
cursor_cleanup_cmd=$(jq -r '.hooks.sessionEnd[0].command' "$INSTALL_HOME/.cursor/hooks.json")
if "$UNDER_TEST" -n -c "$cursor_track_cmd" && "$UNDER_TEST" -n -c "$cursor_cleanup_cmd"; then
    pass "quoted checkout path produces valid Cursor hook commands"
else
    fail "quoted checkout path produces valid Cursor hook commands"
fi
assert_file_mode "new Cursor hooks config is private" 600 "$INSTALL_HOME/.cursor/hooks.json"

# Cursor documents its global hook file at ~/.cursor/hooks.json. A desktop's
# unrelated XDG_CONFIG_HOME must not redirect the integration to an unread path.
XDG_HOME="$TEST_ROOT/xdg"
XDG_CONFIG_HOME="$XDG_HOME" HOME="$INSTALL_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$QUOTED_PLUGIN/tmux-assistant-resurrect.tmux"
if [ -f "$INSTALL_HOME/.cursor/hooks.json" ] && [ ! -e "$XDG_HOME/cursor/hooks.json" ]; then
    pass "Cursor hook install ignores unrelated XDG_CONFIG_HOME"
else
    fail "Cursor hook install ignores unrelated XDG_CONFIG_HOME"
fi

# Re-running the entrypoint must not duplicate either hook.
HOME="$INSTALL_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$QUOTED_PLUGIN/tmux-assistant-resurrect.tmux"
assert_eq "Cursor SessionStart installation is idempotent" 1 \
    "$(jq '[.hooks.sessionStart[]? | select((.command // "") | contains("cursor-session-track"))] | length' "$INSTALL_HOME/.cursor/hooks.json")"
assert_eq "Cursor SessionEnd installation is idempotent" 1 \
    "$(jq '[.hooks.sessionEnd[]? | select((.command // "") | contains("cursor-session-cleanup"))] | length' "$INSTALL_HOME/.cursor/hooks.json")"

# Both JSON hook installers use opt-out, preserving the user's dotfile links,
# modes, unrelated hooks/settings, and the other assistants' default install.
QUOTED_OPTOUT_HOME="$TEST_ROOT/quoted-optout-home"
HOME="$QUOTED_OPTOUT_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$QUOTED_PLUGIN/tmux-assistant-resurrect.tmux"
FAKE_CLAUDE_OPTION=off FAKE_CURSOR_OPTION=off HOME="$QUOTED_OPTOUT_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$QUOTED_PLUGIN/tmux-assistant-resurrect.tmux"
assert_eq "Claude off removes current hooks from a quoted checkout path" 0 \
    "$(jq '[.. | objects | .command? // empty] | length' "$QUOTED_OPTOUT_HOME/.claude/settings.json")"
assert_eq "Cursor off removes current hooks from a quoted checkout path" 0 \
    "$(jq '[.. | objects | .command? // empty] | length' "$QUOTED_OPTOUT_HOME/.cursor/hooks.json")"

json_optout_run() {
    local tool="$1" test_home="$2" option="$3"
    if [ "$tool" = claude ]; then
        FAKE_CLAUDE_OPTION="$option" HOME="$test_home" PATH="$FAKE_BIN:$PATH" \
            "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux"
    else
        FAKE_CURSOR_OPTION="$option" HOME="$test_home" PATH="$FAKE_BIN:$PATH" \
            "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux"
    fi
}
for json_tool in claude cursor; do
    json_home="$TEST_ROOT/optout-$json_tool"
    if [ "$json_tool" = claude ]; then
        json_settings="$json_home/.claude/settings.json"
    else
        json_settings="$json_home/.cursor/hooks.json"
    fi
    json_optout_run "$json_tool" "$json_home" off
    if [ ! -e "$json_settings" ]; then
        pass "$json_tool off does not create hook configuration"
    else
        fail "$json_tool off does not create hook configuration"
    fi
    mkdir -p "$(dirname "$json_settings")"
    jq -n --arg tool "$json_tool" '
        [{command:("echo " + $tool + "-session-track.sh")},
         {command:("bash \"/other/" + $tool + "-session-track.sh.backup\"")},
         {command:("bash \"/other/" + $tool + "-session-cleanup.sh\" && user-command")},
         {command:("user-hook --label " + $tool + "-session-track")}] as $user |
        {hooks: (if $tool == "claude" then {SessionStart:[{hooks:$user}]} else {sessionStart:$user} end)}
    ' > "$json_settings"
    json_lookalikes=$(cat "$json_settings")
    json_optout_run "$json_tool" "$json_home" off
    assert_eq "$json_tool off preserves user commands mentioning tracker names" "$json_lookalikes" "$(cat "$json_settings")"
    jq --arg tool "$json_tool" '
        {command:("bash \"/old/hooks/" + $tool + "-session-track.sh\"")} as $owned |
        if $tool == "claude" then .hooks.SessionStart[0].hooks += [$owned]
        else .hooks.sessionStart += [$owned] end
    ' "$json_settings" > "$json_settings.fixture"
    mv "$json_settings.fixture" "$json_settings"
    json_optout_run "$json_tool" "$json_home" off
    assert_eq "$json_tool off removes owned hooks without removing lookalike user hooks" "$json_lookalikes" "$(cat "$json_settings")"
    rm "$json_settings"
    json_optout_run "$json_tool" "$json_home" on
    json_target="$TEST_ROOT/$json_tool-target.json"
    jq --arg tool "$json_tool" '
        .user_setting = "retained" |
        if $tool == "claude" then
            .hooks.SessionStart += [
                {matcher:"user", hooks:[{command:"user-start"}, {command:"bash \"/old/hooks/claude-session-track.sh\""}, {type:"url", url:"https://example.test/hook"}]},
                {matcher:"missing"}, {matcher:"null", hooks:null}
            ] |
            .hooks.SessionEnd += [{hooks:[{command:"user-end"}, {command:"bash \"/old/hooks/claude-session-cleanup.sh\""}]}]
        else
            .hooks.sessionStart += [{command:"user-start"}, {command:"bash \"/old/hooks/cursor-session-track.sh\""}, {type:"url", url:"https://example.test/hook"}] |
            .hooks.sessionEnd += [{command:"user-end"}, {command:"bash \"/old/hooks/cursor-session-cleanup.sh\""}]
        end
    ' "$json_settings" > "$json_target"
    chmod 2640 "$json_target"
    rm "$json_settings"
    json_middle="$TEST_ROOT/$json_tool-middle.json"
    ln -s "$json_tool-target.json" "$json_middle"
    ln -s "$json_middle" "$json_settings"
    json_optout_run "$json_tool" "$json_home" off
    if [ -L "$json_settings" ] && [ -L "$json_middle" ]; then
        pass "$json_tool off preserves dotfile symlink chains"
    else
        fail "$json_tool off preserves dotfile symlink chains"
    fi
    assert_file_mode "$json_tool off preserves the target mode" 2640 "$json_target"
    assert_eq "$json_tool off removes current and stale managed hooks" 0 \
        "$(jq --arg tool "$json_tool" '[.. | objects | .command? // empty | select(contains($tool + "-session-"))] | length' "$json_target")"
    assert_eq "$json_tool off preserves unrelated hooks" 2 \
        "$(jq '[.. | objects | .command? // empty | select(startswith("user-"))] | length' "$json_target")"
    assert_eq "$json_tool off preserves URL hooks without command" 1 \
        "$(jq '[.. | objects | select(.type? == "url")] | length' "$json_target")"
    assert_eq "$json_tool off preserves unrelated settings" retained "$(jq -r .user_setting "$json_target")"
    if [ "$json_tool" = claude ]; then
        assert_eq "Claude off preserves missing/null hook groups" 2 \
            "$(jq '[.hooks.SessionStart[] | select(.matcher == "missing" or .matcher == "null")] | length' "$json_target")"
        assert_eq "Claude off leaves Cursor enabled" 1 \
            "$(jq '[.hooks.sessionStart[]? | select((.command // "") | contains("cursor-session-track"))] | length' "$json_home/.cursor/hooks.json")"
    else
        assert_eq "Cursor off leaves Claude enabled" 1 \
            "$(jq '[.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))] | length' "$json_home/.claude/settings.json")"
    fi
    json_before=$(cat "$json_target")
    json_optout_run "$json_tool" "$json_home" off
    assert_eq "$json_tool off stays disabled and idempotent" "$json_before" "$(cat "$json_target")"
    json_optout_run "$json_tool" "$json_home" on
    assert_eq "$json_tool on reinstalls exactly the two native hooks" 2 \
        "$(jq --arg tool "$json_tool" '[.. | objects | .command? // empty | select(contains($tool + "-session-"))] | length' "$json_settings")"

    # The enabled installer must leave the whole chain intact for both tools,
    # so the refusal test below can reuse it without re-establishing it.
    if [ -L "$json_settings" ] && [ -L "$json_middle" ]; then
        pass "$json_tool on preserves the dotfile symlink chain"
    else
        fail "$json_tool on preserves the dotfile symlink chain"
    fi
    printf '{invalid\n' > "$json_target"
    json_optout_run "$json_tool" "$json_home" off 2>/dev/null
    assert_eq "$json_tool off leaves malformed JSON unchanged" '{invalid' "$(cat "$json_target")"
    assert_eq "$json_tool opt-out leaves no temporary file" '' \
        "$(find "$TEST_ROOT" -name "$json_tool-target.json.tmp.*" -print -quit)"
done

# Dotfile managers commonly symlink hooks.json. Updating Cursor hooks must
# preserve that file identity instead of replacing the link with a regular file.
SYMLINK_CURSOR_HOME="$TEST_ROOT/symlink-cursor-home"
SYMLINK_CURSOR_TARGET="$TEST_ROOT/cursor-hooks-target.json"
SYMLINK_CURSOR_LINK="$TEST_ROOT/links/cursor-hooks-link.json"
mkdir -p "$SYMLINK_CURSOR_HOME/.cursor" "$TEST_ROOT/links"
printf '{"version":1,"hooks":{"sessionStart":[{"command":"user-own-hook"}],"sessionEnd":[{"command":"user-own-end"}]}}\n' > "$SYMLINK_CURSOR_TARGET"
chmod 2640 "$SYMLINK_CURSOR_TARGET"
ln -s ../cursor-hooks-target.json "$SYMLINK_CURSOR_LINK"
ln -s ../../links/cursor-hooks-link.json "$SYMLINK_CURSOR_HOME/.cursor/hooks.json"
HOME="$SYMLINK_CURSOR_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux"
if [ -L "$SYMLINK_CURSOR_HOME/.cursor/hooks.json" ] && [ -L "$SYMLINK_CURSOR_LINK" ] && \
   jq -e '
       (.version == 1) and
       ([.hooks.sessionStart[]? | select((.command // "") == "user-own-hook")] | length == 1) and
       ([.hooks.sessionEnd[]? | select((.command // "") == "user-own-end")] | length == 1) and
       ([.hooks.sessionStart[]? | select((.command // "") | contains("cursor-session-track"))] | length == 1) and
       ([.hooks.sessionEnd[]? | select((.command // "") | contains("cursor-session-cleanup"))] | length == 1)
   ' \
       "$SYMLINK_CURSOR_TARGET" >/dev/null; then
    pass "Cursor hook update preserves a symlinked hooks.json"
else
    fail "Cursor hook update preserves a symlinked hooks.json"
fi
assert_file_mode "Cursor hook update preserves the symlink target mode" 2640 "$SYMLINK_CURSOR_TARGET"
assert_eq "Cursor hook update cleans up its target-side temporary file" "" \
    "$(find "$TEST_ROOT" -name 'cursor-hooks-target.json.tmp.*' -print -quit)"
if command -v just >/dev/null 2>&1; then
    if HOME="$SYMLINK_CURSOR_HOME" PATH="$FAKE_BIN:$PATH" \
       just --justfile "$ROOT_DIR/justfile" uninstall-cursor-hook >/dev/null 2>&1; then
        if [ -L "$SYMLINK_CURSOR_HOME/.cursor/hooks.json" ] && [ -L "$SYMLINK_CURSOR_LINK" ] && \
           jq -e '
               (.version == 1) and
               ([.hooks.sessionStart[]? | select((.command // "") == "user-own-hook")] | length == 1) and
               ([.hooks.sessionEnd[]? | select((.command // "") == "user-own-end")] | length == 1) and
               ([.hooks.sessionStart[]? | select((.command // "") | contains("cursor-session-track"))] | length == 0) and
               ([.hooks.sessionEnd[]? | select((.command // "") | contains("cursor-session-cleanup"))] | length == 0)
           ' "$SYMLINK_CURSOR_TARGET" >/dev/null; then
            pass "Cursor uninstall atomically updates a symlink target"
        else
            fail "Cursor uninstall atomically updates a symlink target"
        fi
    else
        fail "Cursor uninstall recipe succeeds for a symlink target"
    fi
    assert_file_mode "Cursor uninstall preserves the symlink target mode" 2640 "$SYMLINK_CURSOR_TARGET"
    assert_eq "Cursor uninstall cleans up its target-side temporary file" "" \
        "$(find "$TEST_ROOT" -name 'cursor-hooks-target.json.tmp.*' -print -quit)"
else
    skip "Cursor symlink uninstall test (just unavailable)"
fi

# A chain deeper than the bounded resolver must be refused without touching the
# final file. This also pins the guard against cyclic links without relying on
# platform-specific ELOOP behavior from test(1).
DEEP_CURSOR_HOME="$TEST_ROOT/deep-cursor-home"
DEEP_CURSOR_TARGET="$TEST_ROOT/deep-cursor-target.json"
DEEP_CURSOR_LINKS="$TEST_ROOT/deep-links"
mkdir -p "$DEEP_CURSOR_HOME/.cursor" "$DEEP_CURSOR_LINKS"
printf '{"untouched":true}\n' > "$DEEP_CURSOR_TARGET"
i=15
while [ "$i" -ge 0 ]; do
    if [ "$i" -eq 15 ]; then
        ln -s ../deep-cursor-target.json "$DEEP_CURSOR_LINKS/link-$i"
    else
        ln -s "link-$((i + 1))" "$DEEP_CURSOR_LINKS/link-$i"
    fi
    i=$((i - 1))
done
ln -s ../../deep-links/link-0 "$DEEP_CURSOR_HOME/.cursor/hooks.json"
deep_install_output=$(HOME="$DEEP_CURSOR_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux" 2>&1)
case "$deep_install_output" in
    *"refusing deep or cyclic symlink chain"*) pass "Cursor install refuses an over-deep symlink chain" ;;
    *) fail "Cursor install refuses an over-deep symlink chain" ;;
esac
if jq -e '.untouched == true and (keys | length == 1)' "$DEEP_CURSOR_TARGET" >/dev/null; then
    pass "Cursor install leaves an over-deep symlink target unchanged"
else
    fail "Cursor install leaves an over-deep symlink target unchanged"
fi
assert_eq "Cursor deep-link refusal leaves no temporary file" "" \
    "$(find "$TEST_ROOT" -name 'deep-cursor-target.json.tmp.*' -print -quit)"
if command -v just >/dev/null 2>&1; then
    deep_uninstall_output=$(HOME="$DEEP_CURSOR_HOME" PATH="$FAKE_BIN:$PATH" \
        just --justfile "$ROOT_DIR/justfile" uninstall-cursor-hook 2>&1)
    case "$deep_uninstall_output" in
        *"refusing deep or cyclic symlink chain"*) pass "Cursor uninstall refuses an over-deep symlink chain" ;;
        *) fail "Cursor uninstall refuses an over-deep symlink chain" ;;
    esac
    if jq -e '.untouched == true and (keys | length == 1)' "$DEEP_CURSOR_TARGET" >/dev/null; then
        pass "Cursor uninstall leaves an over-deep symlink target unchanged"
    else
        fail "Cursor uninstall leaves an over-deep symlink target unchanged"
    fi
else
    skip "Cursor deep-link uninstall test (just unavailable)"
fi

# Exactly 16 symlink hops is the supported boundary and must still update the
# target. Together with the over-deep fixture above, this pins the guard's edge.
BOUNDARY_CURSOR_HOME="$TEST_ROOT/boundary-cursor-home"
BOUNDARY_CURSOR_TARGET="$TEST_ROOT/boundary-cursor-target.json"
BOUNDARY_CURSOR_LINKS="$TEST_ROOT/boundary-links"
mkdir -p "$BOUNDARY_CURSOR_HOME/.cursor" "$BOUNDARY_CURSOR_LINKS"
printf '{"version":1,"hooks":{"sessionStart":[{"command":"boundary-user-hook"}]}}\n' > "$BOUNDARY_CURSOR_TARGET"
i=14
while [ "$i" -ge 0 ]; do
    if [ "$i" -eq 14 ]; then
        ln -s ../boundary-cursor-target.json "$BOUNDARY_CURSOR_LINKS/link-$i"
    else
        ln -s "link-$((i + 1))" "$BOUNDARY_CURSOR_LINKS/link-$i"
    fi
    i=$((i - 1))
done
ln -s ../../boundary-links/link-0 "$BOUNDARY_CURSOR_HOME/.cursor/hooks.json"
HOME="$BOUNDARY_CURSOR_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux"
if jq -e '
    ([.hooks.sessionStart[]? | select((.command // "") == "boundary-user-hook")] | length == 1) and
    ([.hooks.sessionStart[]? | select((.command // "") | contains("cursor-session-track"))] | length == 1) and
    ([.hooks.sessionEnd[]? | select((.command // "") | contains("cursor-session-cleanup"))] | length == 1)
' "$BOUNDARY_CURSOR_TARGET" >/dev/null; then
    pass "Cursor install accepts exactly 16 symlink hops"
else
    fail "Cursor install accepts exactly 16 symlink hops"
fi
if command -v just >/dev/null 2>&1; then
    if HOME="$BOUNDARY_CURSOR_HOME" PATH="$FAKE_BIN:$PATH" \
       just --justfile "$ROOT_DIR/justfile" uninstall-cursor-hook >/dev/null 2>&1 &&
       jq -e '
           ([.hooks.sessionStart[]? | select((.command // "") == "boundary-user-hook")] | length == 1) and
           ([.hooks.sessionStart[]? | select((.command // "") | contains("cursor-session-track"))] | length == 0) and
           ([.hooks.sessionEnd[]? | select((.command // "") | contains("cursor-session-cleanup"))] | length == 0)
       ' "$BOUNDARY_CURSOR_TARGET" >/dev/null; then
        pass "Cursor uninstall accepts exactly 16 symlink hops"
    else
        fail "Cursor uninstall accepts exactly 16 symlink hops"
    fi
else
    skip "Cursor boundary-link uninstall test (just unavailable)"
fi

# A malformed user file must be preserved and must not make the aggregate
# uninstall stop before the remaining integrations are cleaned up.
MALFORMED_CURSOR_HOME="$TEST_ROOT/malformed-cursor-home"
mkdir -p "$MALFORMED_CURSOR_HOME/.cursor"
printf '{not-json\n' > "$MALFORMED_CURSOR_HOME/.cursor/hooks.json"
if ! command -v just >/dev/null 2>&1; then
    skip "Cursor malformed-config uninstall test (just unavailable)"
elif HOME="$MALFORMED_CURSOR_HOME" just --justfile "$ROOT_DIR/justfile" uninstall-cursor-hook >/dev/null 2>&1 && \
     [ "$(sed -n '1p' "$MALFORMED_CURSOR_HOME/.cursor/hooks.json")" = '{not-json' ]; then
    pass "Cursor uninstall preserves malformed hooks.json and stays non-fatal"
else
    fail "Cursor uninstall preserves malformed hooks.json and stays non-fatal"
fi

save_cmd=$(sed -n 's/^set-option -g @resurrect-hook-post-save-all //p' "$TMUX_CALLS")
if "$UNDER_TEST" -n -c "$save_cmd"; then
    pass "quoted checkout path produces a valid tmux save hook"
else
    fail "quoted checkout path produces a valid tmux save hook"
fi

# Print word N of a hook value after the same eval tmux-resurrect applies.
eval_hook_word() {
    local n="$2"
    eval "set -- $1"
    printf '%s' "${!n:-}"
}

# A TPM install lives under $HOME, which is where hook_command defers "$HOME".
# That must not leak into tmux options: tmux 3.4 reads every `$` back as `\$`,
# and tmux-resurrect eval's the hook, so bash got the literal path
# "$HOME/.../save-assistant-sessions.sh" and neither hook ever ran.
TPM_HOME="$TEST_ROOT/tpm-home"
mkdir -p "$TPM_HOME/.tmux/plugins"
ln -s "$ROOT_DIR" "$TPM_HOME/.tmux/plugins/tmux-assistant-resurrect"
TPM_TMUX_CALLS="$TEST_ROOT/tpm-tmux-calls"
TMUX_CALLS="$TPM_TMUX_CALLS" HOME="$TPM_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$TPM_HOME/.tmux/plugins/tmux-assistant-resurrect/tmux-assistant-resurrect.tmux"
for hook in save restore; do
    hook_cmd=$(sed -n "s/^set-option -g @resurrect-hook-post-${hook}-all //p" "$TPM_TMUX_CALLS")
    hook_script="$TPM_HOME/.tmux/plugins/tmux-assistant-resurrect/scripts/${hook}-assistant-sessions.sh"
    case "$hook_cmd" in
        *'$'*) fail "TPM install keeps \$ out of the tmux ${hook} hook (got '$hook_cmd')" ;;
        *) pass "TPM install keeps \$ out of the tmux ${hook} hook" ;;
    esac
    # Expand the value exactly as tmux-resurrect's execute_hook does (eval),
    # after the escaping tmux 3.4 applies on read-back.
    read_back=${hook_cmd//\$/\\\$}
    if [ "$(eval_hook_word "$read_back" 1)" = bash ] &&
       [ "$(eval_hook_word "$read_back" 2)" = "$hook_script" ]; then
        pass "TPM install ${hook} hook resolves to its script after tmux read-back"
    else
        fail "TPM install ${hook} hook resolves to its script after tmux read-back (got '$(eval_hook_word "$read_back" 2)')"
    fi
done

# The same round trip through a real tmux server, when one is available, so a
# tmux release that escapes differently is caught rather than assumed.
if command -v tmux >/dev/null 2>&1; then
    real_tmux=$(command -v tmux)
    tmux_sock="tar-hardening-$$"
    if env -u TMUX "$real_tmux" -L "$tmux_sock" -f /dev/null new-session -d 2>/dev/null; then
        hook_cmd=$(sed -n 's/^set-option -g @resurrect-hook-post-save-all //p' "$TPM_TMUX_CALLS")
        "$real_tmux" -L "$tmux_sock" set-option -g @resurrect-hook-post-save-all "$hook_cmd"
        read_back=$("$real_tmux" -L "$tmux_sock" show-option -gqv @resurrect-hook-post-save-all)
        "$real_tmux" -L "$tmux_sock" kill-server 2>/dev/null || true
        assert_eq "TPM install save hook survives a real tmux read-back" \
            "$TPM_HOME/.tmux/plugins/tmux-assistant-resurrect/scripts/save-assistant-sessions.sh" \
            "$(eval_hook_word "$read_back" 2)"
    else
        skip "real tmux read-back of the save hook (tmux server would not start)"
    fi
else
    skip "real tmux read-back of the save hook (tmux unavailable)"
fi

# Missing jq should be a true no-op for Claude configuration, rather than
# creating an empty settings file that this invocation cannot safely update.
NO_JQ_BIN="$TEST_ROOT/no-jq-bin"
mkdir -p "$NO_JQ_BIN"
for utility in bash dirname grep ln mkdir readlink rm sed; do
    ln -s "$(command -v "$utility")" "$NO_JQ_BIN/$utility"
done
ln -s "$FAKE_BIN/tmux" "$NO_JQ_BIN/tmux"
NO_JQ_HOME="$TEST_ROOT/no-jq-home"
HOME="$NO_JQ_HOME" PATH="$NO_JQ_BIN" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux"
if [ ! -e "$NO_JQ_HOME/.claude/settings.json" ]; then
    pass "missing jq does not create an unusable Claude settings file"
else
    fail "missing jq does not create an unusable Claude settings file"
fi
if [ ! -e "$NO_JQ_HOME/.cursor/hooks.json" ]; then
    pass "missing jq does not create an unusable Cursor hooks file"
else
    fail "missing jq does not create an unusable Cursor hooks file"
fi

# A colliding regular plugin file is user data and must not be overwritten.
COLLISION_HOME="$TEST_ROOT/collision-home"
mkdir -p "$COLLISION_HOME/.config/opencode/plugins"
printf 'user plugin\n' >"$COLLISION_HOME/.config/opencode/plugins/session-tracker.js"
HOME="$COLLISION_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux" 2>/dev/null
assert_eq "OpenCode regular-file collision is preserved" "user plugin" \
    "$(sed -n '1p' "$COLLISION_HOME/.config/opencode/plugins/session-tracker.js")"

# ln -sf follows a destination symlink-to-directory on common platforms. The
# installer must replace that symlink itself rather than writing into its target.
SYMLINK_HOME="$TEST_ROOT/symlink-home"
SYMLINK_TARGET="$TEST_ROOT/unrelated-directory"
mkdir -p "$SYMLINK_HOME/.config/opencode/plugins" "$SYMLINK_TARGET"
ln -s "$SYMLINK_TARGET" "$SYMLINK_HOME/.config/opencode/plugins/session-tracker.js"
HOME="$SYMLINK_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux"
if [ -L "$SYMLINK_HOME/.config/opencode/plugins/session-tracker.js" ] && \
   [ ! -e "$SYMLINK_TARGET/opencode-session-track.js" ]; then
    pass "OpenCode installer does not follow a destination directory symlink"
else
    fail "OpenCode installer does not follow a destination directory symlink"
fi

# OpenCode's opt-out must undo our existing link, not only prevent a new one.
# Otherwise V2 continues loading the incompatible plugin after an upgrade.
OPEN_INSTALL_HOME="$TEST_ROOT/open-install-home"
OPEN_INSTALL_FILE="$OPEN_INSTALL_HOME/.config/opencode/plugins/session-tracker.js"
OPEN_SOURCE="$ROOT_DIR/hooks/opencode-session-track.js"
open_install() {
    HOME="$OPEN_INSTALL_HOME" PATH="$FAKE_BIN:$PATH" \
        "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux" 2>"$TEST_ROOT/open-install.stderr"
}
assert_open_absent() {
    if [ ! -e "$OPEN_INSTALL_FILE" ] && [ ! -L "$OPEN_INSTALL_FILE" ]; then
        pass "$1"
    else
        fail "$1"
    fi
}

for open_version in '1.0.142' '1.18.34' 'v1.18.34' 'opencode v1.18.34' '1.18.34-beta.1+test'; do
    FAKE_OPENCODE_VERSION="$open_version" open_install
    assert_eq "OpenCode $open_version installs the native V1 tracker" "$OPEN_SOURCE" "$(readlink "$OPEN_INSTALL_FILE")"
done
open_install
assert_eq "OpenCode V1 install is idempotent" "$OPEN_SOURCE" "$(readlink "$OPEN_INSTALL_FILE")"

OPEN_PROBES="$TEST_ROOT/open-probes"
FAKE_OPENCODE_OPTION=off OPENCODE_PROBES="$OPEN_PROBES" open_install
assert_open_absent "OpenCode off removes our current link"
FAKE_OPENCODE_OPTION=off OPENCODE_PROBES="$OPEN_PROBES" open_install
assert_open_absent "OpenCode off stays disabled on the next tmux start"
assert_eq "OpenCode off skips executing the binary" false "$([ -e "$OPEN_PROBES" ] && echo true || echo false)"
assert_eq "OpenCode off keeps Claude SessionStart tracking installed" 1 \
    "$(jq '[.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))] | length' "$OPEN_INSTALL_HOME/.claude/settings.json")"
assert_eq "OpenCode off keeps Cursor tracking installed" 1 \
    "$(jq '[.hooks.sessionStart[]? | select((.command // "") | contains("cursor-session-track"))] | length' "$OPEN_INSTALL_HOME/.cursor/hooks.json")"
FAKE_OPENCODE_OPTION=on open_install
assert_eq "OpenCode on re-enables V1 installation" "$OPEN_SOURCE" "$(readlink "$OPEN_INSTALL_FILE")"

# The V2 tracker is a plugin directory with a TUI part. It is linked as a whole
# beside the V1 file, and each host loads only its own.
OPEN2_INSTALL_LINK="$OPEN_INSTALL_HOME/.config/opencode/plugins/assistant-resurrect"
OPEN2_SOURCE="$ROOT_DIR/hooks/opencode2"
assert_open2_absent() {
    if [ ! -e "$OPEN2_INSTALL_LINK" ] && [ ! -L "$OPEN2_INSTALL_LINK" ]; then
        pass "$1"
    else
        fail "$1"
    fi
}
assert_open2_absent "OpenCode V1 does not install the V2 tracker"

for open_version in '2.0.22' 'opencode v2.0.22' 'v2.0.0-beta.1' '3.0.0' '0.0.0-dev-20443' 'local' '' '1.18.34 extra' $'diagnostic\n1.18.34'; do
    open_install
    FAKE_OPENCODE_VERSION="$open_version" open_install
    assert_open_absent "OpenCode [$open_version] removes an already-linked V1 tracker"
    FAKE_OPENCODE_VERSION="$open_version" open_install
    assert_open_absent "OpenCode [$open_version] never reinstalls an incompatible tracker"
done

for open_version in '2.0.22' 'opencode v2.2.7' 'v2.0.0-beta.1'; do
    open_install
    FAKE_OPENCODE_VERSION="$open_version" open_install
    assert_eq "OpenCode [$open_version] installs the V2 tracker" "$OPEN2_SOURCE" "$(readlink "$OPEN2_INSTALL_LINK")"
    FAKE_OPENCODE_VERSION="$open_version" open_install
    assert_eq "OpenCode [$open_version] V2 install is idempotent" "$OPEN2_SOURCE" "$(readlink "$OPEN2_INSTALL_LINK")"
done
for open_version in '3.0.0' '0.0.0-dev-20443' 'local' '' '2.0.22 extra'; do
    FAKE_OPENCODE_VERSION='2.0.22' open_install
    FAKE_OPENCODE_VERSION="$open_version" open_install
    assert_open2_absent "OpenCode [$open_version] removes an already-linked V2 tracker"
done
FAKE_OPENCODE_VERSION='2.0.22' open_install
open_install
assert_open2_absent "downgrading to V1 removes the V2 tracker"
assert_eq "downgrading to V1 restores the V1 tracker" "$OPEN_SOURCE" "$(readlink "$OPEN_INSTALL_FILE")"
FAKE_OPENCODE_VERSION='2.0.22' open_install
FAKE_OPENCODE_OPTION=off FAKE_OPENCODE_VERSION='2.0.22' open_install
assert_open2_absent "OpenCode off removes the V2 tracker"
open_install
FAKE_OPENCODE_STATUS=1 open_install
assert_open_absent "failed OpenCode version probe removes the incompatible tracker"

open_install
cat >"$FAKE_BIN/opencode2" <<'OPENCODE2'
#!/usr/bin/env bash
printf 'opencode v2.0.22\n'
OPENCODE2
chmod +x "$FAKE_BIN/opencode2"
open_install
assert_open_absent "V1 opencode with V2 opencode2 removes the shared incompatible tracker"
assert_eq "V1 opencode with V2 opencode2 installs the V2 tracker" "$OPEN2_SOURCE" "$(readlink "$OPEN2_INSTALL_LINK")"
open_install
assert_open_absent "mixed V1/V2 installation stays disabled on the next tmux start"
rm "$FAKE_BIN/opencode2"
open_install
assert_open2_absent "removing the V2 command removes the V2 tracker"
rm -f "$OPEN_INSTALL_FILE"

# Stale paths may be dangling after a TPM/Nix/worktree change. Remove the link
# itself without following it. Unrelated links and regular files are user data.
for open_option in off on; do
    ln -s '/removed/checkout/hooks/opencode-session-track.js' "$OPEN_INSTALL_FILE"
    FAKE_OPENCODE_OPTION="$open_option" FAKE_OPENCODE_VERSION='opencode v2.0.22' open_install
    assert_open_absent "OpenCode $open_option removes a dangling tracker from a stale checkout"

    printf 'user plugin\n' >"$OPEN_INSTALL_FILE"
    FAKE_OPENCODE_OPTION="$open_option" FAKE_OPENCODE_VERSION='opencode v2.0.22' open_install
    assert_eq "OpenCode $open_option preserves a regular file on V2" 'user plugin' "$(cat "$OPEN_INSTALL_FILE")"
    rm "$OPEN_INSTALL_FILE"

    ln -s "$SYMLINK_TARGET" "$OPEN_INSTALL_FILE"
    FAKE_OPENCODE_OPTION="$open_option" FAKE_OPENCODE_VERSION='opencode v2.0.22' open_install
    assert_eq "OpenCode $open_option preserves an unrelated symlink on V2" "$SYMLINK_TARGET" "$(readlink "$OPEN_INSTALL_FILE")"
    rm "$OPEN_INSTALL_FILE"

    rm -f "$OPEN2_INSTALL_LINK"
    ln -s '/removed/checkout/hooks/opencode2' "$OPEN2_INSTALL_LINK"
    FAKE_OPENCODE_OPTION="$open_option" open_install
    assert_open2_absent "OpenCode $open_option removes a dangling V2 tracker from a stale checkout"

    mkdir "$OPEN2_INSTALL_LINK"
    printf 'user plugin\n' >"$OPEN2_INSTALL_LINK/tui.js"
    FAKE_OPENCODE_OPTION="$open_option" FAKE_OPENCODE_VERSION='opencode v2.0.22' open_install
    assert_eq "OpenCode $open_option preserves a user's plugin directory of the same name" 'user plugin' "$(cat "$OPEN2_INSTALL_LINK/tui.js")"
    rm -r "$OPEN2_INSTALL_LINK"

    ln -s "$SYMLINK_TARGET" "$OPEN2_INSTALL_LINK"
    FAKE_OPENCODE_OPTION="$open_option" FAKE_OPENCODE_VERSION='opencode v2.0.22' open_install
    assert_eq "OpenCode $open_option preserves an unrelated symlink at the V2 path" "$SYMLINK_TARGET" "$(readlink "$OPEN2_INSTALL_LINK")"
    rm "$OPEN2_INSTALL_LINK"
done

OPEN_INSTALL_HOME="$TEST_ROOT/open-disabled-home"
OPEN_INSTALL_FILE="$OPEN_INSTALL_HOME/.config/opencode/plugins/session-tracker.js"
FAKE_OPENCODE_OPTION=off open_install
assert_eq "OpenCode off does not create a plugin directory" false \
    "$([ -e "$OPEN_INSTALL_HOME/.config/opencode" ] && echo true || echo false)"
FAKE_OPENCODE_VERSION='3.0.0' open_install
assert_eq "an unrecognized OpenCode version does not create a plugin directory" false \
    "$([ -e "$OPEN_INSTALL_HOME/.config/opencode" ] && echo true || echo false)"
FAKE_OPENCODE_VERSION='opencode v2.0.22' open_install
assert_eq "OpenCode V2 installs its tracker into a fresh home" "$ROOT_DIR/hooks/opencode2" \
    "$(readlink "$OPEN_INSTALL_HOME/.config/opencode/plugins/assistant-resurrect")"
rm -rf "$OPEN_INSTALL_HOME/.config/opencode"

# NO_JQ_BIN contains only the entrypoint's shell utilities, no OpenCode binary.
HOME="$OPEN_INSTALL_HOME" PATH="$NO_JQ_BIN" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux"
assert_open_absent "missing OpenCode binary does not install an unverified tracker"
mkdir -p "$(dirname "$OPEN_INSTALL_FILE")"
ln -s "$OPEN_SOURCE" "$OPEN_INSTALL_FILE"
HOME="$OPEN_INSTALL_HOME" PATH="$NO_JQ_BIN" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux"
assert_open_absent "missing OpenCode binary removes our existing tracker"

# Claude state writes ignore malformed capture-env names, are valid JSON, and
# remain private even when the configured state directory itself is shared.
cat >"$FAKE_BIN/ps" <<'PS'
#!/usr/bin/env bash
case " $* " in
    *' comm= '*) printf 'claude\n' ;;
    *' ppid= '*) printf '1\n' ;;
esac
PS
chmod +x "$FAKE_BIN/ps"
CLAUDE_STATE="$TEST_ROOT/claude-state"
mkdir -m 0755 "$CLAUDE_STATE"
FAKE_TMUX_OPTION='GOOD_ENV BAD-NAME 9INVALID' \
GOOD_ENV='captured value' \
TMUX_ASSISTANT_RESURRECT_DIR="$CLAUDE_STATE" \
PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/hooks/claude-session-track.sh" <<<'{"session_id":"claude-test"}'
claude_file=$(find "$CLAUDE_STATE" -name 'claude-*.json' -type f -print -quit)
assert_eq "Claude hook captures valid environment names" "captured value" \
    "$(jq -r '.env.GOOD_ENV' "$claude_file")"
assert_eq "Claude hook skips invalid environment names" false \
    "$(jq '(.env | has("BAD-NAME")) or (.env | has("9INVALID"))' "$claude_file")"
assert_file_mode "Claude state file is private" 600 "$claude_file"
assert_eq "Claude state write leaves no temporary file" 0 \
    "$(find "$CLAUDE_STATE" -name '*.tmp' -o -name '.claude-*' | wc -l | tr -d ' ')"

# The capture-env option is data: a `*` in it must not glob against the hook's
# cwd and promote a file name to a captured variable.
GLOB_CWD="$TEST_ROOT/claude-glob-cwd"
mkdir -p "$GLOB_CWD"
: >"$GLOB_CWD/GLOBBED"
rm -f "$CLAUDE_STATE"/claude-*.json
(cd "$GLOB_CWD" && FAKE_TMUX_OPTION='*' GLOBBED='leaked' \
    TMUX_ASSISTANT_RESURRECT_DIR="$CLAUDE_STATE" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/hooks/claude-session-track.sh" <<<'{"session_id":"claude-glob"}')
claude_file=$(find "$CLAUDE_STATE" -name 'claude-*.json' -type f -print -quit)
assert_eq "Claude hook does not glob-expand the capture-env option" false \
    "$(jq '.env | has("GLOBBED")' "$claude_file")"

# The hook is best-effort: a ps that answers nothing must not abort the
# ancestry walk, and a jq that fails on one variable must not lose the file.
cat >"$FAKE_BIN/ps" <<'PS'
#!/usr/bin/env bash
exit 1
PS
chmod +x "$FAKE_BIN/ps"
REAL_JQ=$(command -v jq)
FLAKY_BIN="$TEST_ROOT/flaky-bin"
mkdir -p "$FLAKY_BIN"
cat >"$FLAKY_BIN/jq" <<JQ
#!/usr/bin/env bash
# Partial output before the failure: the hook must discard it, not splice it in.
case " \$* " in *' --arg k '*) printf '{"tmux_pane":"%%7","GOOD_ENV":"val'; exit 1 ;; esac
exec "$REAL_JQ" "\$@"
JQ
chmod +x "$FLAKY_BIN/jq"
rm -f "$CLAUDE_STATE"/claude-*.json
if FAKE_TMUX_OPTION='GOOD_ENV' GOOD_ENV='value' TMUX_PANE='%7' \
    TMUX_ASSISTANT_RESURRECT_DIR="$CLAUDE_STATE" PATH="$FLAKY_BIN:$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/hooks/claude-session-track.sh" <<<'{"session_id":"claude-flaky"}'; then
    pass "Claude hook exits 0 when ps and a per-variable jq call fail"
else
    fail "Claude hook exits 0 when ps and a per-variable jq call fail"
fi
claude_file=$(find "$CLAUDE_STATE" -name 'claude-*.json' -type f -print -quit)
assert_eq "Claude hook still records the session when env capture degrades" \
    $'claude-flaky\t%7\tfalse' \
    "$(jq -r '[.session_id, .env.tmux_pane, (.env | has("GOOD_ENV"))] | @tsv' "${claude_file:-/dev/null}" 2>/dev/null)"
if PATH="$FAKE_BIN:$PATH" TMUX_ASSISTANT_RESURRECT_DIR="$CLAUDE_STATE" \
    "$UNDER_TEST" "$ROOT_DIR/hooks/claude-session-cleanup.sh" <<<'{"session_id":"claude-flaky"}' &&
    [ -z "$(find "$CLAUDE_STATE" -name 'claude-*.json' -type f -print -quit)" ]; then
    pass "Claude cleanup hook removes the file when ps answers nothing"
else
    fail "Claude cleanup hook removes the file when ps answers nothing"
fi
cat >"$FAKE_BIN/ps" <<'PS'
#!/usr/bin/env bash
case " $* " in
    *' comm= '*) printf 'claude\n' ;;
    *' ppid= '*) printf '1\n' ;;
esac
PS
chmod +x "$FAKE_BIN/ps"

# `just clean` must reap every tool's state file, including Cursor's, which
# keys its file by `pid` rather than Claude's `ppid`.
CLEAN_STATE="$TEST_ROOT/clean-state"
mkdir -p "$CLEAN_STATE"
printf '{"tool":"cursor","session_id":"dead","pid":2147483000}\n' >"$CLEAN_STATE/cursor-2147483000.json"
printf '{"tool":"cursor","session_id":"alive","pid":%s}\n' "$$" >"$CLEAN_STATE/cursor-$$.json"
printf '{"tool":"claude","session_id":"alive","ppid":%s}\n' "$$" >"$CLEAN_STATE/claude-$$.json"
if command -v just >/dev/null 2>&1; then
    if TMUX_ASSISTANT_RESURRECT_DIR="$CLEAN_STATE" PATH="$FAKE_BIN:$PATH" \
        just --justfile "$ROOT_DIR/justfile" --working-directory "$ROOT_DIR" clean >/dev/null 2>&1; then
        assert_eq "just clean removes a dead Cursor state file and keeps live ones" \
            $'claude-'"$$"$'.json\ncursor-'"$$"'.json' \
            "$(find "$CLEAN_STATE" -name '*.json' -exec basename {} \; | sort)"
    else
        fail "just clean succeeds with Cursor state files present"
    fi
else
    skip "just clean Cursor test (just unavailable)"
fi

# OpenCode writes use a private temporary inode followed by atomic rename.
OPEN_STATE="$TEST_ROOT/open state"
mkdir -m 0755 "$OPEN_STATE"
MODULE_COPY="$TEST_ROOT/opencode-session-track.mjs"
cp "$ROOT_DIR/hooks/opencode-session-track.js" "$MODULE_COPY"
MODULE_URL=$(python3 -c 'import pathlib,sys; print(pathlib.Path(sys.argv[1]).as_uri())' "$MODULE_COPY")
node_result=$(MODULE_URL="$MODULE_URL" TMUX_ASSISTANT_RESURRECT_DIR="$OPEN_STATE" \
    PATH="$FAKE_BIN:$PATH" node --input-type=module <<'NODE'
import { statSync, readFileSync, readdirSync } from "fs";
const { SessionTracker } = await import(process.env.MODULE_URL);
const plugin = await SessionTracker({ client: {}, directory: "/work" });
await plugin.event({ event: { type: "session.created", properties: { info: { id: "open-test" } } } });
const file = `${process.env.TMUX_ASSISTANT_RESURRECT_DIR}/opencode-${process.pid}.json`;
const mode = (statSync(file).mode & 0o777).toString(8);
const data = JSON.parse(readFileSync(file, "utf8"));
const temps = readdirSync(process.env.TMUX_ASSISTANT_RESURRECT_DIR).filter((name) => name.endsWith(".tmp")).length;
console.log(`${mode}\t${data.session_id}\t${temps}`);
NODE
)
assert_eq "OpenCode state write is private, valid, and atomic" $'600\topen-test\t0' "$node_result"

# Subagent (parentID) and archived sessions are not resumable. The plugin must
# leave the last top-level id in place, matching opencode_db.py's exclusions.
node_result=$(MODULE_URL="$MODULE_URL" TMUX_ASSISTANT_RESURRECT_DIR="$OPEN_STATE" \
    PATH="$FAKE_BIN:$PATH" node --input-type=module <<'NODE'
import { readFileSync, existsSync } from "fs";
const { SessionTracker } = await import(process.env.MODULE_URL);
const plugin = await SessionTracker({ client: {}, directory: "/work" });
const file = `${process.env.TMUX_ASSISTANT_RESURRECT_DIR}/opencode-${process.pid}.json`;
const current = () => (existsSync(file) ? JSON.parse(readFileSync(file, "utf8")).session_id : "<none>");
const send = (type, info) => plugin.event({ event: { type, properties: { info, sessionID: info.id } } });
await send("session.created", { id: "parent" });
await send("session.created", { id: "child", parentID: "parent" });
const afterChild = current();
await send("session.updated", { id: "other", time: { archived: 1 } });
const afterOtherArchived = current();
await send("session.created", { id: "next-parent", time: { created: 1 } });
const afterNext = current();
await send("session.updated", { id: "next-parent", time: { created: 1, archived: 2 } });
const afterOwnArchived = current();
console.log(`${afterChild}\t${afterOtherArchived}\t${afterNext}\t${afterOwnArchived}`);
NODE
)
assert_eq "OpenCode plugin ignores subagent sessions and drops its own archived one" \
    $'parent\tparent\tnext-parent\t<none>' "$node_result"

# The file names the session in use. session.updated fires for every session
# that changes (a rename in the picker, say), so it may only refresh the one on
# record; a user message or an explicit TUI selection moves the record, but a
# subagent's "user" message (sent by the task tool) never does. A session the
# plugin has not seen is looked up through the client, once; one the lookup
# cannot confirm (unknown, or the call throws) is not recorded, since it might
# be a subagent.
node_result=$(MODULE_URL="$MODULE_URL" TMUX_ASSISTANT_RESURRECT_DIR="$OPEN_STATE" \
    PATH="$FAKE_BIN:$PATH" node --input-type=module <<'NODE'
import { readFileSync, existsSync } from "fs";
const { SessionTracker } = await import(process.env.MODULE_URL);
const lookups = [];
const known = { old: { id: "old", title: "from server" }, "old-child": { id: "old-child", parentID: "old" } };
const client = { session: { get: async ({ path }) => { lookups.push(path.id); if (path.id === "broken") throw new Error("down"); return { data: known[path.id] }; } } };
const plugin = await SessionTracker({ client, directory: "/work" });
const file = `${process.env.TMUX_ASSISTANT_RESURRECT_DIR}/opencode-${process.pid}.json`;
const read = () => (existsSync(file) ? JSON.parse(readFileSync(file, "utf8")) : null);
const current = () => read()?.session_id ?? "<none>";
const ev = (type, properties) => plugin.event({ event: { type, properties } });
const userMessage = (sessionID) => ev("message.updated", { info: { id: `msg-${sessionID}`, sessionID, role: "user" }, sessionID });
const out = [];
await ev("session.created", { info: { id: "a", title: "A" } });
await ev("session.created", { info: { id: "b", title: "B" } });
await userMessage("a");
out.push(current());                                   // a: prompted
await ev("session.updated", { info: { id: "b", title: "B renamed" } });
out.push(current());                                   // a: rename elsewhere ignored
await ev("message.updated", { info: { id: "m2", sessionID: "b", role: "assistant" } });
out.push(current());                                   // a: assistant messages do not move it
await ev("session.created", { info: { id: "sub", parentID: "a" } });
await userMessage("sub");
out.push(current());                                   // a: subagent prompt ignored
await ev("session.updated", { info: { id: "a", title: "A renamed" } });
out.push(read()?.session?.title);                      // A renamed: own metadata refreshed
await ev("tui.session.select", { sessionID: "b" });
out.push(`${current()}:${read()?.session?.title}`);    // b:B renamed: selection, cached metadata
await userMessage("old");
out.push(`${current()}:${read()?.session?.title}`);    // old:from server: looked up
await userMessage("old-child");
out.push(current());                                   // old: looked-up child ignored
await userMessage("old");
out.push(lookups.join(","));                           // old,old-child: one lookup each
await userMessage("unknown");
await userMessage("broken");
out.push(current());                                   // old: unconfirmed sessions not recorded
await ev("session.deleted", { info: { id: "old" } });
out.push(current());                                   // <none>: deleted record dropped
console.log(out.join("\t"));
NODE
)
assert_eq "OpenCode plugin records the session in use, not every session that changes" \
    $'a\ta\ta\ta\tA renamed\tb:B renamed\told:from server\told\told,old-child\told\t<none>' "$node_result"

# A plugin must not turn SIGTERM into a successful process exit. This subprocess
# stays alive after plugin initialization so the observed status is signal-based.
TMUX_ASSISTANT_RESURRECT_DIR="$OPEN_STATE" MODULE_URL="$MODULE_URL" \
    PATH="$FAKE_BIN:$PATH" node --input-type=module <<'NODE' &
const { SessionTracker } = await import(process.env.MODULE_URL);
const plugin = await SessionTracker({ client: {}, directory: "/work" });
await plugin.event({ event: { type: "session.created", properties: { info: { id: "signal-test" } } } });
setInterval(() => {}, 1000);
NODE
node_pid=$!
signal_state="$OPEN_STATE/opencode-$node_pid.json"
for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -f "$signal_state" ] && break
    sleep 0.1
done
if [ -f "$signal_state" ]; then
    pass "OpenCode plugin wrote state before the signal"
else
    fail "OpenCode plugin wrote state before the signal"
fi
kill -TERM "$node_pid"
set +e
wait "$node_pid" 2>/dev/null
node_status=$?
set -e
assert_eq "OpenCode plugin preserves SIGTERM exit semantics" 143 "$node_status"
if [ ! -e "$signal_state" ]; then
    pass "OpenCode plugin removes state before signal termination"
else
    fail "OpenCode plugin removes state before signal termination"
fi

# The OpenCode 2 tracker reads the displayed session from the TUI's router. A
# fake context drives the decisions the real-binary contract test cannot reach
# without a second pane: tab switches, subagent and archived sessions, session
# data that has not loaded yet, a file removed behind its back, and disposal.
OPEN2_STATE="$TEST_ROOT/open2 state"
MODULE2_COPY="$TEST_ROOT/opencode2-tui.mjs"
cp "$ROOT_DIR/hooks/opencode2/tui.js" "$MODULE2_COPY"
MODULE2_URL=$(python3 -c 'import pathlib,sys; print(pathlib.Path(sys.argv[1]).as_uri())' "$MODULE2_COPY")
node_result=$(MODULE_URL="$MODULE2_URL" TMUX_ASSISTANT_RESURRECT_DIR="$OPEN2_STATE" \
    PATH="$FAKE_BIN:$PATH" node --input-type=module <<'NODE'
import { existsSync, mkdirSync, readFileSync, statSync, unlinkSync, writeFileSync } from "fs";
const plugin = (await import(process.env.MODULE_URL)).default;
const dir = process.env.TMUX_ASSISTANT_RESURRECT_DIR;
const file = `${dir}/opencode-${process.pid}.json`;
const current = () => (existsSync(file) ? JSON.parse(readFileSync(file, "utf8")).session_id : "<none>");
const sessions = {
  top: { id: "top", location: { directory: "/work" } },
  other: { id: "other" },
  child: { id: "child", parentID: "top" },
  archived: { id: "archived", time: { archived: 1 } },
};
let route = { type: "home" };
let loaded = true;
let poll;
const context = {
  ui: { router: { current: () => route } },
  data: {
    session: {
      get: (id) => (loaded ? sessions[id] : undefined),
      root: (id) => {
        let session = sessions[id];
        while (session?.parentID) session = sessions[session.parentID];
        return session?.id;
      },
    },
    listen: (callback) => {
      poll = callback;
      return () => {};
    },
  },
  location: { directory: "/context" },
};
const show = (sessionID) => {
  route = sessionID ? { type: "session", sessionID } : { type: "home" };
  poll();
  return current();
};
// A predecessor with this PID left a file behind; the TUI starts on the home screen.
mkdirSync(dir, { recursive: true });
writeFileSync(file, JSON.stringify({ session_id: "predecessor" }));
const dispose = plugin.setup(context);
const out = [current()];
out.push(show("top"));
out.push(`${(statSync(file).mode & 0o777).toString(8)}:${JSON.parse(readFileSync(file, "utf8")).cwd}`);
out.push(show("other"));
out.push(show("child"));
out.push(show("archived"));
out.push(show("top"));
unlinkSync(file);
out.push(show("top"));
out.push(show(null));
// Session data not loaded: a child must not be recorded while it may still load...
loaded = false;
out.push(show("child"));
loaded = true;
out.push(show("child"));
// ...and neither is anything else unverified, however long the data stays away.
show(null);
loaded = false;
show("other");
show("other");
out.push(show("other"));
dispose();
out.push(current());
out.push(String(process.listenerCount("SIGINT") + process.listenerCount("SIGTERM")));
console.log(out.join("\t"));
NODE
)
assert_eq "OpenCode 2 tracker follows the displayed session" \
    $'<none>\ttop\t600:/work\tother\ttop\t<none>\ttop\ttop\t<none>\t<none>\ttop\t<none>\t<none>\t0' "$node_result"

# SQLite read-only URIs must encode valid filename metacharacters.
DB_ROOT="$TEST_ROOT/db?#files"
mkdir -p "$DB_ROOT/codex"
python3 - "$DB_ROOT/opencode?#.sqlite" "$DB_ROOT/codex/state_1.sqlite" <<'PY'
import sqlite3
import sys

open_db = sqlite3.connect(sys.argv[1])
open_db.execute("CREATE TABLE session (id TEXT, directory TEXT, time_updated INTEGER)")
open_db.execute("INSERT INTO session VALUES (?, ?, ?)", ("open-db-test", "/work", 10))
open_db.commit()
open_db.close()

codex_db = sqlite3.connect(sys.argv[2])
codex_db.execute("CREATE TABLE threads (id TEXT, cwd TEXT, updated_at REAL, archived INTEGER)")
codex_db.execute("INSERT INTO threads VALUES (?, ?, ?, ?)", ("codex-db-test", "/work", 20, 0))
codex_db.commit()
codex_db.close()
PY
assert_eq "OpenCode DB helper supports URI metacharacters" open-db-test \
    "$(python3 "$ROOT_DIR/scripts/py/opencode_db.py" "$DB_ROOT/opencode?#.sqlite" /work)"
assert_eq "Codex DB helper supports URI metacharacters" codex-db-test \
    "$(python3 "$ROOT_DIR/scripts/py/codex_state_db.py" "$DB_ROOT/codex" /work 10)"

# OpenCode v2 moved sessions to session_v2. Child (subagent) and archived
# sessions must never be chosen over the live top-level conversation.
python3 - "$DB_ROOT/opencode-v2.sqlite" <<'PY'
import sqlite3
import sys

db = sqlite3.connect(sys.argv[1])
db.execute(
    "CREATE TABLE session_v2 (id TEXT, directory TEXT, parent_id TEXT, "
    "time_archived INTEGER, time_updated INTEGER)"
)
db.executemany(
    "INSERT INTO session_v2 VALUES (?, ?, ?, ?, ?)",
    [
        ("ses_top", "/work", None, None, 10),
        ("ses_child", "/work", "ses_top", None, 30),
        ("ses_archived", "/work", None, 25, 40),
        ("ses_other_dir", "/elsewhere", None, None, 50),
    ],
)
db.commit()
db.close()
PY
assert_eq "OpenCode DB helper reads v2 top-level sessions" ses_top \
    "$(python3 "$ROOT_DIR/scripts/py/opencode_db.py" "$DB_ROOT/opencode-v2.sqlite" /work)"

# V1 and V2 can share opencode.db. With both tables populated, the pane's
# version picks the table, and the helper asks for it when it is missing.
python3 - "$DB_ROOT/opencode-mixed.sqlite" <<'PY'
import sqlite3
import sys

db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE session (id TEXT, directory TEXT, time_updated INTEGER)")
db.execute("INSERT INTO session VALUES (?, ?, ?)", ("ses_v1", "/work", 10))
db.execute(
    "CREATE TABLE session_v2 (id TEXT, directory TEXT, parent_id TEXT, "
    "time_archived INTEGER, time_updated INTEGER)"
)
db.execute("INSERT INTO session_v2 VALUES (?, ?, ?, ?, ?)", ("ses_v2", "/work", None, None, 20))
db.commit()
db.close()
PY
assert_eq "OpenCode DB helper reads v1 table for a v1 pane" ses_v1 \
    "$(python3 "$ROOT_DIR/scripts/py/opencode_db.py" "$DB_ROOT/opencode-mixed.sqlite" /work 1)"
assert_eq "OpenCode DB helper reads v2 table for a v2 pane" ses_v2 \
    "$(python3 "$ROOT_DIR/scripts/py/opencode_db.py" "$DB_ROOT/opencode-mixed.sqlite" /work 2)"
assert_eq "OpenCode DB helper prefers v2 table for an unknown pane" ses_v2 \
    "$(python3 "$ROOT_DIR/scripts/py/opencode_db.py" "$DB_ROOT/opencode-mixed.sqlite" /work unknown)"
mixed_rc=0
mixed_out=$(python3 "$ROOT_DIR/scripts/py/opencode_db.py" "$DB_ROOT/opencode-mixed.sqlite" /work) || mixed_rc=$?
assert_eq "OpenCode DB helper requests the pane version for a shared database" "3:" "${mixed_rc}:${mixed_out}"

# Non-finite SQLite values compare surprisingly (NaN is never less than a
# finite process start). They must not outrank a valid thread.
python3 - "$DB_ROOT/codex/state_2.sqlite" <<'PY'
import sqlite3
import sys

db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE threads (id TEXT, cwd TEXT, updated_at, archived INTEGER)")
db.executemany(
    "INSERT INTO threads VALUES (?, ?, ?, ?)",
    [
        ("codex-nan", "/work", "nan", 0),
        ("codex-inf", "/work", "inf", 0),
        ("codex-finite", "/work", 20, 0),
    ],
)
db.commit()
db.close()
PY
assert_eq "Codex DB helper rejects non-finite update times" codex-finite \
    "$(python3 "$ROOT_DIR/scripts/py/codex_state_db.py" "$DB_ROOT/codex" /work 10)"

# Session roots are user-writable and may contain corrupt files. Bound logical
# header reads so one giant unterminated line cannot force unbounded allocation.
OVERSIZED_DIR="$TEST_ROOT/oversized-jsonl"
mkdir -p "$OVERSIZED_DIR"
python3 - "$OVERSIZED_DIR/session.jsonl" <<'PY'
import sys
with open(sys.argv[1], "w", encoding="utf-8") as output:
    output.write("x" * (1024 * 1024 + 1))
PY
assert_eq "JSONL header helper rejects oversized records" "" \
    "$(python3 "$ROOT_DIR/scripts/py/jsonl_header_sid.py" "$OVERSIZED_DIR/session.jsonl")"
assert_eq "JSONL selector rejects oversized records" "" \
    "$(python3 "$ROOT_DIR/scripts/py/select_jsonl_session.py" /work 10 '' "$OVERSIZED_DIR")"
assert_eq "Codex rollout lookup rejects oversized records" "" \
    "$(python3 "$ROOT_DIR/scripts/py/codex_rollout.py" "$OVERSIZED_DIR" /work 10)"
: >"$OVERSIZED_DIR/empty.jsonl"
assert_eq "JSONL header helper handles an empty binary file" "" \
    "$(python3 "$ROOT_DIR/scripts/py/jsonl_header_sid.py" "$OVERSIZED_DIR/empty.jsonl")"
printf '%s\n' '[]' >"$OVERSIZED_DIR/non-object.jsonl"
assert_eq "JSONL header helper skips non-object records" "" \
    "$(python3 "$ROOT_DIR/scripts/py/jsonl_header_sid.py" "$OVERSIZED_DIR/non-object.jsonl")"
assert_eq "JSONL selector skips non-object records" "" \
    "$(python3 "$ROOT_DIR/scripts/py/select_jsonl_session.py" /work 10 '' "$OVERSIZED_DIR")"
assert_eq "Codex rollout lookup skips non-object records" "" \
    "$(python3 "$ROOT_DIR/scripts/py/codex_rollout.py" "$OVERSIZED_DIR" /work 10)"

# The bound is bytes, not decoded characters: a valid UTF-8 header containing
# multibyte text must still be rejected once its on-disk line exceeds 1 MiB.
MULTIBYTE_SESSION_DIR="$TEST_ROOT/multibyte-session"
MULTIBYTE_CODEX_DIR="$TEST_ROOT/multibyte-codex"
mkdir -p "$MULTIBYTE_SESSION_DIR" "$MULTIBYTE_CODEX_DIR"
python3 - "$MULTIBYTE_SESSION_DIR/session.jsonl" "$MULTIBYTE_CODEX_DIR/rollout.jsonl" <<'PY'
import json
import sys

padding = "é" * 600_000
with open(sys.argv[1], "w", encoding="utf-8") as output:
    output.write(json.dumps({"type": "session", "id": "too-large", "cwd": "/work", "padding": padding}, ensure_ascii=False) + "\n")
with open(sys.argv[2], "w", encoding="utf-8") as output:
    output.write(json.dumps({"type": "session_meta", "payload": {"id": "too-large", "cwd": "/work", "padding": padding}}, ensure_ascii=False) + "\n")
PY
assert_eq "JSONL header helper applies its limit to raw UTF-8 bytes" "" \
    "$(python3 "$ROOT_DIR/scripts/py/jsonl_header_sid.py" "$MULTIBYTE_SESSION_DIR/session.jsonl")"
assert_eq "JSONL selector applies its limit to raw UTF-8 bytes" "" \
    "$(python3 "$ROOT_DIR/scripts/py/select_jsonl_session.py" /work 10 '' "$MULTIBYTE_SESSION_DIR")"
assert_eq "Codex rollout lookup applies its limit to raw UTF-8 bytes" "" \
    "$(python3 "$ROOT_DIR/scripts/py/codex_rollout.py" "$MULTIBYTE_CODEX_DIR" /work 10)"

# Schema drift is expected for versioned Codex databases and must be a quiet,
# successful fallback so the rollout lookup can run next.
BAD_CODEX="$TEST_ROOT/bad-codex"
mkdir -p "$BAD_CODEX"
python3 - "$BAD_CODEX/state_99.sqlite" <<'PY'
import sqlite3
import sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE future_schema (id TEXT)")
db.close()
PY
if bad_output=$(python3 "$ROOT_DIR/scripts/py/codex_state_db.py" "$BAD_CODEX" /work 10 2>&1); then
    assert_eq "Codex DB schema drift is a quiet fallback" "" "$bad_output"
else
    fail "Codex DB schema drift is a quiet fallback"
fi

# The status recipe must inspect the same custom resurrect directory as the
# save/restore hooks instead of reporting only the legacy ~/.tmux location.
STATUS_HOME="$TEST_ROOT/status-home"
STATUS_RESURRECT="$TEST_ROOT/custom-resurrect"
mkdir -p "$STATUS_HOME" "$STATUS_RESURRECT"
cat >"$STATUS_RESURRECT/assistant-sessions.json" <<'JSON'
{"timestamp":"2026-08-27T00:00:00Z","sessions":[{"tool":"claude","pane":"work:0.0","session_id":"status-test"}]}
JSON
if command -v just >/dev/null 2>&1; then
    status_output=$(HOME="$STATUS_HOME" TMUX_RESURRECT_DIR="$STATUS_RESURRECT" \
        just --justfile "$ROOT_DIR/justfile" --working-directory "$ROOT_DIR" status)
    case "$status_output" in
        *'Last save: 2026-08-27T00:00:00Z (1 session(s))'*'claude in work:0.0: status-test'*)
            pass "status reads assistant sessions from resurrect_data_dir"
            ;;
        *)
            fail "status reads assistant sessions from resurrect_data_dir"
            ;;
    esac
else
    skip "status resolver test (just is unavailable)"
fi

# --- scripts/lib-fs.sh, the shared resolver, exercised directly ---------------
# The inline copies this replaced could only be reached through a full install,
# so the failure modes below had no direct coverage. resolve_symlink_target
# distinguishes "cannot read a link" (1) from "too deep or cyclic" (2); every
# caller prints a different message for each.
# shellcheck source=../scripts/lib-fs.sh
source "$ROOT_DIR/scripts/lib-fs.sh"
FS_ROOT="$TEST_ROOT/libfs"
mkdir -p "$FS_ROOT/sub"
printf 'x\n' >"$FS_ROOT/real.json"
ln -s real.json "$FS_ROOT/one"
ln -s one "$FS_ROOT/two"
ln -s ../real.json "$FS_ROOT/sub/rel"

assert_eq "lib-fs: a plain file resolves to itself" "$FS_ROOT/real.json" \
    "$(resolve_symlink_target "$FS_ROOT/real.json")"
assert_eq "lib-fs: a one-hop link resolves" "$FS_ROOT/real.json" \
    "$(resolve_symlink_target "$FS_ROOT/one")"
assert_eq "lib-fs: a two-hop link resolves" "$FS_ROOT/real.json" \
    "$(resolve_symlink_target "$FS_ROOT/two")"
assert_eq "lib-fs: a relative link resolves against its own directory" "$FS_ROOT/sub/../real.json" \
    "$(resolve_symlink_target "$FS_ROOT/sub/rel")"

# 16 readlinks is the supported boundary; the 17th must be refused with 2.
# fs_chain N builds "0" as a real file and 1..N as links, so resolving link N
# costs exactly N readlinks.
fs_chain() {
    local dir="$1" hops="$2" i
    mkdir -p "$dir"
    printf 'x\n' >"$dir/0"
    i=1
    while [ "$i" -le "$hops" ]; do
        ln -s "$((i - 1))" "$dir/$i"
        i=$((i + 1))
    done
}
fs_chain "$FS_ROOT/ok" 16
assert_eq "lib-fs: 16 hops resolve" "$FS_ROOT/ok/0" "$(resolve_symlink_target "$FS_ROOT/ok/16")"
fs_chain "$FS_ROOT/deep" 17
fs_deep_rc=0
resolve_symlink_target "$FS_ROOT/deep/17" >/dev/null || fs_deep_rc=$?
assert_eq "lib-fs: the 17th hop is refused with 2" "2" "$fs_deep_rc"
ln -s cycle-b "$FS_ROOT/cycle-a"
ln -s cycle-a "$FS_ROOT/cycle-b"
fs_cycle_rc=0
resolve_symlink_target "$FS_ROOT/cycle-a" >/dev/null || fs_cycle_rc=$?
assert_eq "lib-fs: a cycle returns 2 rather than spinning" "2" "$fs_cycle_rc"

# Status 1, the unreadable-link branch, is otherwise unreachable here: a path
# that passes `[ -L ]` normally reads back fine. Stub readlink to force it, so
# the status each caller branches on is actually covered.
FS_FAKE_READLINK="$TEST_ROOT/fake-readlink"
mkdir -p "$FS_FAKE_READLINK"
printf '#!/bin/sh\nexit 1\n' >"$FS_FAKE_READLINK/readlink"
chmod +x "$FS_FAKE_READLINK/readlink"
fs_unreadable_rc=0
PATH="$FS_FAKE_READLINK:$PATH" resolve_symlink_target "$FS_ROOT/one" >/dev/null || fs_unreadable_rc=$?
assert_eq "lib-fs: a readlink failure returns 1" "1" "$fs_unreadable_rc"

assert_eq "lib-fs: file_mode_of reads a mode" "2640" \
    "$(chmod 2640 "$FS_ROOT/real.json" && file_mode_of "$FS_ROOT/real.json")"
fs_mode_rc=0
file_mode_of "$FS_ROOT/does-not-exist" >/dev/null || fs_mode_rc=$?
assert_eq "lib-fs: file_mode_of fails on a missing file" "1" "$fs_mode_rc"

# --- a symlinked ~/.tmux.conf survives configure-tmux and unconfigure-tmux ---
# This is the case the shared helper was extracted for: both recipes wrote the
# config with a bare `mktemp` + `mv`, which replaced the link with a regular
# file and reset its mode. Nothing covered ~/.tmux.conf before -- the existing
# tmux.conf tests use a plain file.
TMUX_CONF_STORE="$TEST_ROOT/tmuxconf-store"
TMUX_CONF_HOME="$TEST_ROOT/tmuxconf-home"
mkdir -p "$TMUX_CONF_STORE" "$TMUX_CONF_HOME"
TMUX_CONF_TARGET="$TMUX_CONF_STORE/tmux.conf"
# Seed the realistic first-install state: a TPM user already has the run
# line, so even the first configure-tmux takes a sed-and-replace path
# rather than only appending -- which is where the link used to be lost.
printf 'set -g mouse on\nrun %s~/.tmux/plugins/tpm/tpm%s\n' "'" "'" >"$TMUX_CONF_TARGET"
chmod 640 "$TMUX_CONF_TARGET"
ln -s "$TMUX_CONF_TARGET" "$TMUX_CONF_HOME/.tmux.conf"

if ! command -v just >/dev/null 2>&1; then
    skip "symlinked ~/.tmux.conf configure/unconfigure test (just unavailable)"
else
    # Capture the status rather than letting set -e abort the suite: a recipe
    # that fails should show up as failed assertions, not a truncated run.
    tmux_conf_rc=0
    HOME="$TMUX_CONF_HOME" just --justfile "$ROOT_DIR/justfile" configure-tmux >/dev/null 2>&1 || tmux_conf_rc=$?
    assert_eq "configure-tmux succeeds on a symlinked config" "0" "$tmux_conf_rc"
    assert_eq "configure-tmux leaves ~/.tmux.conf a symlink" "yes" \
        "$([ -L "$TMUX_CONF_HOME/.tmux.conf" ] && echo yes || echo no)"
    assert_file_mode "configure-tmux preserves the target mode" 640 "$TMUX_CONF_TARGET"
    assert_eq "configure-tmux writes one managed block through the link" "1" \
        "$(grep -cF -- '--- begin tmux-assistant-resurrect ---' "$TMUX_CONF_TARGET")"
    assert_eq "configure-tmux keeps the user's own settings" "1" \
        "$(grep -cF -- 'set -g mouse on' "$TMUX_CONF_TARGET")"
    assert_eq "configure-tmux leaves no temp file beside the target" "" \
        "$(find "$TMUX_CONF_STORE" -name 'tmux.conf.tmp.*' 2>/dev/null)"

    # Run it again: the ordinary `just install` twice. The first run already
    # took a replacement path, because the fixture carries a TPM line; this
    # covers the managed-block removal as well, and the state a user actually
    # re-installs over.
    tmux_reconf_rc=0
    HOME="$TMUX_CONF_HOME" just --justfile "$ROOT_DIR/justfile" configure-tmux >/dev/null 2>&1 || tmux_reconf_rc=$?
    assert_eq "a second configure-tmux succeeds" "0" "$tmux_reconf_rc"
    assert_eq "a second configure-tmux leaves ~/.tmux.conf a symlink" "yes" \
        "$([ -L "$TMUX_CONF_HOME/.tmux.conf" ] && echo yes || echo no)"
    assert_file_mode "a second configure-tmux preserves the target mode" 640 "$TMUX_CONF_TARGET"
    assert_eq "a second configure-tmux still leaves exactly one managed block" "1" \
        "$(grep -cF -- '--- begin tmux-assistant-resurrect ---' "$TMUX_CONF_TARGET")"
    assert_eq "a second configure-tmux keeps the user's own settings" "1" \
        "$(grep -cF -- 'set -g mouse on' "$TMUX_CONF_TARGET")"
    assert_eq "a second configure-tmux leaves no temp file beside the target" "" \
        "$(find "$TMUX_CONF_STORE" -name 'tmux.conf.tmp.*' 2>/dev/null)"

    tmux_unconf_rc=0
    HOME="$TMUX_CONF_HOME" just --justfile "$ROOT_DIR/justfile" unconfigure-tmux >/dev/null 2>&1 || tmux_unconf_rc=$?
    assert_eq "unconfigure-tmux succeeds on a symlinked config" "0" "$tmux_unconf_rc"
    assert_eq "unconfigure-tmux leaves ~/.tmux.conf a symlink" "yes" \
        "$([ -L "$TMUX_CONF_HOME/.tmux.conf" ] && echo yes || echo no)"
    assert_file_mode "unconfigure-tmux preserves the target mode" 640 "$TMUX_CONF_TARGET"
    assert_eq "unconfigure-tmux removes the managed block" "0" \
        "$(grep -cF -- '--- begin tmux-assistant-resurrect ---' "$TMUX_CONF_TARGET")"
    assert_eq "unconfigure-tmux keeps the user's own settings" "1" \
        "$(grep -cF -- 'set -g mouse on' "$TMUX_CONF_TARGET")"
    assert_eq "unconfigure-tmux leaves no temp file beside the target" "" \
        "$(find "$TMUX_CONF_STORE" -name 'tmux.conf.tmp.*' 2>/dev/null)"

    # A plain (non-symlinked) config keeps its own mode too, and the legacy
    # pre-marker lines go in the same pass. configure-tmux now assembles the
    # whole update in one temp file and publishes it once, so there is no
    # window in which the config carries mktemp's 0600; this pins the mode,
    # the legacy strip, the TPM line ending up last, and no leftover temp.
    PLAIN_CONF_HOME="$TEST_ROOT/tmuxconf-plain-home"
    mkdir -p "$PLAIN_CONF_HOME"
    printf 'set -g mouse on\n# tmux-assistant-resurrect\nsource-file ~/.tmux/resurrect-assistants.conf\nrun %s~/.tmux/plugins/tpm/tpm%s\n' "'" "'" \
        >"$PLAIN_CONF_HOME/.tmux.conf"
    chmod 644 "$PLAIN_CONF_HOME/.tmux.conf"
    plain_conf_rc=0
    HOME="$PLAIN_CONF_HOME" just --justfile "$ROOT_DIR/justfile" configure-tmux >/dev/null 2>&1 || plain_conf_rc=$?
    assert_eq "configure-tmux succeeds on a plain legacy config" "0" "$plain_conf_rc"
    assert_file_mode "configure-tmux keeps a plain config's mode" 644 "$PLAIN_CONF_HOME/.tmux.conf"
    assert_eq "configure-tmux drops the legacy source-file line and its comment" "0" \
        "$(grep -cE -- 'resurrect-assistants\.conf|^# tmux-assistant-resurrect$' "$PLAIN_CONF_HOME/.tmux.conf")"
    assert_eq "configure-tmux writes one managed block into a plain config" "1" \
        "$(grep -cF -- '--- begin tmux-assistant-resurrect ---' "$PLAIN_CONF_HOME/.tmux.conf")"
    assert_eq "configure-tmux keeps the user's TPM line as the last line" "run '~/.tmux/plugins/tpm/tpm'" \
        "$(tail -n 1 "$PLAIN_CONF_HOME/.tmux.conf")"
    assert_eq "configure-tmux leaves no temp file beside a plain config" "" \
        "$(find "$PLAIN_CONF_HOME" -name '.tmux.conf.tmp.*' 2>/dev/null)"

    # A read-only config is left alone rather than edited against the user's
    # wishes. Nothing would be lost without the refusal -- it would simply be
    # rewritten -- so the assertion is that the file is untouched.
    RO_CONF_HOME="$TEST_ROOT/tmuxconf-readonly-home"
    mkdir -p "$RO_CONF_HOME"
    printf 'set -g mouse on\n# --- begin tmux-assistant-resurrect ---\nset -g @plugin x\n# --- end tmux-assistant-resurrect ---\n' \
        >"$RO_CONF_HOME/.tmux.conf"
    chmod 444 "$RO_CONF_HOME/.tmux.conf"
    ro_conf_rc=0
    HOME="$RO_CONF_HOME" just --justfile "$ROOT_DIR/justfile" configure-tmux >/dev/null 2>&1 || ro_conf_rc=$?
    assert_eq "a read-only ~/.tmux.conf is refused without an error exit" "0" "$ro_conf_rc"
    assert_eq "a read-only ~/.tmux.conf is left intact" "4" \
        "$(wc -l <"$RO_CONF_HOME/.tmux.conf" | tr -d ' ')"
    assert_eq "a read-only ~/.tmux.conf keeps its managed block" "1" \
        "$(grep -cF -- '--- begin tmux-assistant-resurrect ---' "$RO_CONF_HOME/.tmux.conf")"
    chmod 644 "$RO_CONF_HOME/.tmux.conf"
fi

# Dotfile managers commonly symlink settings.json. Updating Claude hooks must
# preserve that file identity instead of replacing the link with a regular file,
# the same way the Cursor update above already does.
SYMLINK_CLAUDE_HOME="$TEST_ROOT/symlink-claude-home"
SYMLINK_CLAUDE_TARGET="$TEST_ROOT/claude-settings-target.json"
SYMLINK_CLAUDE_LINK="$TEST_ROOT/links/claude-settings-link.json"
mkdir -p "$SYMLINK_CLAUDE_HOME/.claude" "$TEST_ROOT/links"
printf '{"hooks":{"SessionStart":[{"hooks":[{"command":"user-own-hook"}]}]}}\n' >"$SYMLINK_CLAUDE_TARGET"
chmod 2640 "$SYMLINK_CLAUDE_TARGET"
ln -s ../claude-settings-target.json "$SYMLINK_CLAUDE_LINK"
ln -s ../../links/claude-settings-link.json "$SYMLINK_CLAUDE_HOME/.claude/settings.json"
HOME="$SYMLINK_CLAUDE_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux"
if [ -L "$SYMLINK_CLAUDE_HOME/.claude/settings.json" ] && [ -L "$SYMLINK_CLAUDE_LINK" ] && \
    jq -e '
        ([.hooks.SessionStart[]?.hooks[]? | select((.command // "") == "user-own-hook")] | length == 1) and
        ([.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))] | length == 1) and
        ([.hooks.SessionEnd[]?.hooks[]? | select((.command // "") | contains("claude-session-cleanup"))] | length == 1)
    ' \
    "$SYMLINK_CLAUDE_TARGET" >/dev/null; then
    pass "Claude hook update preserves a symlinked settings.json"
else
    fail "Claude hook update preserves a symlinked settings.json"
fi
assert_file_mode "Claude hook update preserves the symlink target mode" 2640 "$SYMLINK_CLAUDE_TARGET"
assert_eq "Claude hook update leaves no temporary file" '' \
    "$(find "$TEST_ROOT" -name 'claude-settings-target.json.tmp.*' -print -quit)"
if command -v just >/dev/null 2>&1; then
    if HOME="$SYMLINK_CLAUDE_HOME" PATH="$FAKE_BIN:$PATH" \
        just --justfile "$ROOT_DIR/justfile" uninstall-claude-hook >/dev/null 2>&1; then
        if [ -L "$SYMLINK_CLAUDE_HOME/.claude/settings.json" ] && [ -L "$SYMLINK_CLAUDE_LINK" ] && \
            jq -e '
                ([.hooks.SessionStart[]?.hooks[]? | select((.command // "") == "user-own-hook")] | length == 1) and
                ([.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))] | length == 0) and
                ([.hooks.SessionEnd[]?.hooks[]? | select((.command // "") | contains("claude-session-cleanup"))] | length == 0)
            ' "$SYMLINK_CLAUDE_TARGET" >/dev/null; then
            pass "Claude uninstall atomically updates a symlink target"
        else
            fail "Claude uninstall atomically updates a symlink target"
        fi
    else
        fail "Claude uninstall recipe succeeds for a symlink target"
    fi
    assert_file_mode "Claude uninstall preserves the symlink target mode" 2640 "$SYMLINK_CLAUDE_TARGET"
    assert_eq "Claude uninstall cleans up its target-side temporary file" "" \
        "$(find "$TEST_ROOT" -name 'claude-settings-target.json.tmp.*' -print -quit)"
    # A SessionStart group with no hooks array must not abort the filter (jq
    # cannot iterate null); the managed hook beside it must still be removed.
    NOHOOKS_HOME="$TEST_ROOT/nohooks-claude-home"
    mkdir -p "$NOHOOKS_HOME/.claude"
    printf '%s\n' '{"hooks":{"SessionStart":[{"matcher":"x"},{"hooks":null},{"hooks":[{"command":"bash /old/claude-session-track.sh"}]}],"SessionEnd":[{"matcher":"y"}]}}' \
        >"$NOHOOKS_HOME/.claude/settings.json"
    if HOME="$NOHOOKS_HOME" PATH="$FAKE_BIN:$PATH" \
        just --justfile "$ROOT_DIR/justfile" uninstall-claude-hook >/dev/null 2>&1; then
        assert_eq "Claude uninstall keeps groups without a hooks array and drops the managed hook" \
            '[{"matcher":"x"},{"hooks":null}]|[{"matcher":"y"}]' \
            "$(jq -c '[.hooks.SessionStart, .hooks.SessionEnd] | map(tojson) | join("|")' -r "$NOHOOKS_HOME/.claude/settings.json")"
    else
        fail "Claude uninstall recipe succeeds when a group lacks a hooks array"
    fi
else
    skip "Claude symlink uninstall test (just unavailable)"
fi

# The Claude install loop has its own depth bound; pin both sides of it, the way
# the Cursor fixtures above pin theirs. Links are relative throughout: on macOS
# /var is itself a symlink, so an absolute chain under $TMPDIR costs two kernel
# traversals per hop and trips ELOOP before this guard is reached.
BOUNDARY_CLAUDE_HOME="$TEST_ROOT/boundary-claude-home"
BOUNDARY_CLAUDE_TARGET="$TEST_ROOT/boundary-claude-target.json"
BOUNDARY_CLAUDE_LINKS="$TEST_ROOT/boundary-claude-links"
mkdir -p "$BOUNDARY_CLAUDE_HOME/.claude" "$BOUNDARY_CLAUDE_LINKS"
printf '{"hooks":{"SessionStart":[{"hooks":[{"command":"boundary-user-hook"}]}]}}\n' >"$BOUNDARY_CLAUDE_TARGET"
i=14
while [ "$i" -ge 0 ]; do
    if [ "$i" -eq 14 ]; then
        ln -s ../boundary-claude-target.json "$BOUNDARY_CLAUDE_LINKS/link-$i"
    else
        ln -s "link-$((i + 1))" "$BOUNDARY_CLAUDE_LINKS/link-$i"
    fi
    i=$((i - 1))
done
ln -s ../../boundary-claude-links/link-0 "$BOUNDARY_CLAUDE_HOME/.claude/settings.json"
HOME="$BOUNDARY_CLAUDE_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux"
if jq -e '
    ([.hooks.SessionStart[]?.hooks[]? | select((.command // "") == "boundary-user-hook")] | length == 1) and
    ([.hooks.SessionStart[]?.hooks[]? | select((.command // "") | contains("claude-session-track"))] | length == 1) and
    ([.hooks.SessionEnd[]?.hooks[]? | select((.command // "") | contains("claude-session-cleanup"))] | length == 1)
' "$BOUNDARY_CLAUDE_TARGET" >/dev/null; then
    pass "Claude install accepts exactly 16 symlink hops"
else
    fail "Claude install accepts exactly 16 symlink hops"
fi

DEEP_CLAUDE_HOME="$TEST_ROOT/deep-claude-home"
DEEP_CLAUDE_TARGET="$TEST_ROOT/deep-claude-target.json"
DEEP_CLAUDE_LINKS="$TEST_ROOT/deep-claude-links"
mkdir -p "$DEEP_CLAUDE_HOME/.claude" "$DEEP_CLAUDE_LINKS"
printf '{"untouched":true}\n' >"$DEEP_CLAUDE_TARGET"
i=15
while [ "$i" -ge 0 ]; do
    if [ "$i" -eq 15 ]; then
        ln -s ../deep-claude-target.json "$DEEP_CLAUDE_LINKS/link-$i"
    else
        ln -s "link-$((i + 1))" "$DEEP_CLAUDE_LINKS/link-$i"
    fi
    i=$((i - 1))
done
ln -s ../../deep-claude-links/link-0 "$DEEP_CLAUDE_HOME/.claude/settings.json"
deep_claude_output=$(HOME="$DEEP_CLAUDE_HOME" PATH="$FAKE_BIN:$PATH" \
    "$UNDER_TEST" "$ROOT_DIR/tmux-assistant-resurrect.tmux" 2>&1)
case "$deep_claude_output" in
    *"refusing deep or cyclic symlink chain"*) pass "Claude install refuses an over-deep symlink chain" ;;
    *) fail "Claude install refuses an over-deep symlink chain" ;;
esac
if jq -e '.untouched == true and (keys | length == 1)' "$DEEP_CLAUDE_TARGET" >/dev/null; then
    pass "Claude install leaves an over-deep symlink target unchanged"
else
    fail "Claude install leaves an over-deep symlink target unchanged"
fi

if [ "${REQUIRE_JUST:-0}" = "1" ] && [ "$skips" -ne 0 ]; then
    fail "this run requires every just-backed plugin-hardening test ($skips skipped)"
fi

printf '\n%d passed, %d failed, %d skipped\n' "$passes" "$failures" "$skips"
[ "$failures" -eq 0 ]
