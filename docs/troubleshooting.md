# Troubleshooting and limitations

[← Back to README](../README.md)

## Troubleshooting

| Symptom | Check |
|---------|-------|
| Save finds 0 sessions | Run `ps -eo pid= -o ppid= -o args= \| grep -E 'claude\|agent\|copilot\|opencode\|codex\|pi\|omp\|grok\|agy\|kiro-cli\|rovo\|vibe'` to verify assistants are running |
| Session ID missing for Claude | Verify the hook is installed: `jq '.hooks.SessionStart' ~/.claude/settings.json` |
| Session ID missing, hook *is* installed | Check `assistant-save.log` — a `no session ID available` line names the state file it looked for. If that directory is empty but `ls ~/.local/state/tmux-assistant-resurrect` elsewhere is not, the two sides disagree on the path; see [State directory](configuration.md#state-directory) |
| Session ID missing for Cursor Agent CLI | Verify the hook is installed: `jq '.hooks.sessionStart' ~/.cursor/hooks.json`, and that `@assistant-resurrect-cursor` is not `off`. Only the `agent`/`cursor-agent` CLI is tracked, not Cursor Desktop |
| Session ID missing for Copilot | Check `ls ~/.copilot/session-state/*/inuse.*.lock` — the number in the filename must be the native Copilot PID from `ps`. If you set `COPILOT_HOME`, the save hook must see it too (tmux hooks do not inherit your shell profile; use `tmux set-environment -g COPILOT_HOME ...`) |
| Session ID missing for OpenCode | Launch with `-s <id>`, or verify the plugin: `ls ~/.config/opencode/plugins/session-tracker.js` (OpenCode v1) or `ls ~/.config/opencode/plugins/assistant-resurrect` (OpenCode v2). The DB fallback follows `XDG_DATA_HOME` (default `~/.local/share`); on macOS set it for tmux too (`tmux set-environment -g XDG_DATA_HOME ...`) |
| Session ID missing for Codex | Verify `session-tags.jsonl` under `CODEX_HOME` (default `~/.codex`) lists your Codex PID. If you set `CODEX_HOME`, the save hook reads it from the process on Linux/WSL; on macOS set it for tmux too (`tmux set-environment -g CODEX_HOME ...`) |
| Session ID missing for Pi | Verify session files exist under `~/.pi/agent/sessions/--<cwd>--/*.jsonl` and that pane cwd matches the Pi session cwd |
| Session ID missing for Grok | Verify `~/.grok/active_sessions.json` exists and contains an entry with your Grok process's PID: `jq '.[] \| select(.pid == <PID>)' ~/.grok/active_sessions.json`. If you set `GROK_HOME`, the save hook reads it from the Grok process on Linux/WSL; on macOS set it for tmux too (`tmux set-environment -g GROK_HOME ...`) |
| Session ID missing for Kiro CLI | Find the lock-holding PID under the pane (`ps -eo pid,ppid,args`): `kiro-cli-chat acp` in the default TUI, the `bun` TUI process with `--v3`. Check it appears in a lock: `find "${KIRO_HOME:-$HOME/.kiro}/sessions" \( -path '*/cli/*.lock' -o -path '*/sess_*/.lock' \) -exec grep -l '"pid":<PID>,' {} +` (use the Kiro process's `KIRO_HOME` if your shell does not have it). The matching metadata (`cli/<uuid>.json` or `sess_<uuid>/session.json`) must exist too. If you set `KIRO_HOME`, the save hook reads it from the process on Linux/WSL; on macOS set it for tmux too (`tmux set-environment -g KIRO_HOME ...`). `--classic`/`--legacy-ui` panes keep no lock and cannot be resolved |
| Session ID missing for Antigravity CLI | agy is resolved from the log file its process has open. A brand-new, still-empty conversation has no selection event yet and is skipped by design; launching with `--conversation <UUID>` also works. See [Antigravity CLI](assistants.md#antigravity-cli-agy) |
| Session ID missing for Rovo CLI | Verify the [event hook](assistants.md#rovo-cli) is configured and is the *only* command for each of its events, finish a turn and check for `rovo-<pid>.json` in the plugin state directory. The pane cwd must match `workspace_path` in the saved session's `metadata.json` under `~/.rovo/sessions` (a `sessions.persistenceDir` elsewhere is not read). Check Rovo's `event_hooks.log` (path under `eventHooks` in `/config`) for the hook's runs |
| Session ID missing for Mistral Vibe | Find the `vibe-app-server` PID under the pane (`ps -eo pid,ppid,args`) and check a lease names it: `grep -l "\"process_id\":<PID>" "${VIBE_HOME:-$HOME/.vibe}"/logs/session/active/*.lock.json`, and that the session payload exists under `logs/session/unified/<uuid>/` (or a legacy `session_<ts>_<hex>/`). If you set `VIBE_HOME`, the save hook reads it from the process on Linux/WSL; on macOS set it for tmux too (`tmux set-environment -g VIBE_HOME ...`) |
| Session ID missing for Oh My Pi | The primary method is a terminal breadcrumb under `$XDG_STATE_HOME/omp` (or `~/.local/state/omp`); verify the pane tty matches the breadcrumb file. Fallback is `--resume` / `-r` / `--restore` in process args. `--session-dir` or `--profile` scoped JSONL lookup is also used when those flags are present |
| Codex/OpenCode/Pi session ID missing (python3 methods) | The save hook auto-detects `python3` in common locations. If your setup uses a non-standard path, set it in tmux: `set-environment -g PATH "/your/python3/dir:$PATH"` |
| Restore launches but assistant says "session not found" | The session ID may have expired. This is normal — start a fresh session and the next save will pick up the new ID |
| Assistants launch twice after restore | Make sure assistants are **not** listed in `@resurrect-processes` — the plugin handles all resuming via the post-restore hook |
| `just test` fails with Docker errors | Ensure Docker is running and you have network access (the image pulls npm packages) |

## Limitations

- **Running state is not preserved**: Assistants restart with their conversation
  history loaded, but any in-flight tool calls or pending operations are lost.
  Oh My Pi is the exception: with an omp that supports `--restore`, and unless
  `@assistant-resurrect-omp-restore` is `off`, the interrupted turn and its
  pending tool calls are continued (see
  [Oh My Pi: continuing an interrupted turn](configuration.md#oh-my-pi-continuing-an-interrupted-turn)).
- **Deleted working directories are not replayed**: If a saved pane's working
  directory no longer exists, restore leaves that pane at its shell instead of
  launching the assistant in an unrelated fallback directory.
- **Session-less modes require one user action per command**: Until you add an
  observed command to the voucher, that pane deliberately returns as a shell.
- **The voucher is user authority**: `relaunch-add` warns about known hazard
  tokens, but a user can hand-edit a dangerous command into the file. A vouched
  command is relaunched on every restore without further confirmation. The
  safety property is “nothing runs that you did not vouch for exactly,” not
  “nothing dangerous” and not “nothing unattended.”
- **Flattened argv is lossy**: `ps` cannot preserve quoted multi-word argument
  boundaries. The advisory shape filter excludes those commands instead of
  proposing a replay it cannot reproduce exactly.
- **Binary-name collisions remain possible**: Short names such as `pi`, `omp`,
  and `grok` can identify an unrelated process. Bare commands are never eligible
  for relaunch, and an exact user voucher is still required.
- **Hazard warnings are deliberately incomplete**: The `relaunch-add` list is
  advisory only. It does not participate in save or restore authorization and
  cannot silently become a maintainer-owned command allowlist.
- **First save after install (chicken-and-egg)**: An assistant must expose a
  session ID before it can be saved. Claude, Cursor and OpenCode normally do this at
  session start. **A Copilot session you have not typed into yet cannot be
  restored**: Copilot only makes a session resumable once it has content, so an
  idle pane sitting at a fresh Copilot prompt comes back as a plain shell.
  Codex/OpenCode (`-s`) and Pi (`--session`) can expose IDs directly in args.
- **Claude process title**: Claude Code sets `process.title = 'claude'`, but on
  macOS arm64 (v2.1.44+) `ps -eo args=` still shows full args. CLI flags like
  `--dangerously-skip-permissions` are captured from `ps` at save time. If a
  future version hides args, `cli_args` will be empty and restore falls back to
  bare resume commands.
- **Kiro CLI scope**: Verified with kiro-cli 2.22.0 on Linux, in the default
  TUI (v2 engine) and with `--v3`. Both rely on session lock files that are not a
  documented interface, so a Kiro update may require changes here. The classic
  UI (`--classic`/`--legacy-ui`) keeps its conversations in a SQLite database
  with no per-process lock, so its panes are detected but not resolved and are
  not resumed. `--agent-engine v1` and macOS have not been tested.
- **Rovo CLI scope**: Standalone interactive `rovo` or `rovo run` with the
  default session store (`~/.rovo/sessions`). The ACLI extension
  (`acli rovodev`), ACP, web and one-shot invocations are outside this scope.
  A store relocated with `sessions.persistenceDir` or `--config-file` is not
  read, and launches with `--worktree`, `--web`, `--config-file`, a positional
  prompt or an unknown flag are not detected: those panes are skipped rather
  than resumed with a guessed session. If a session switch does not fire a
  hook, send a prompt before saving. Rovo may run only the first command of
  an event, so do not append the tracking hook to an event that already has a
  command (see [Rovo CLI](assistants.md#rovo-cli)). The hook payload, the
  `~/.rovo` session layout and the accepted flags are observed on Rovo
  202612.18.1, not documented upstream.
- **Mistral Vibe scope**: Verified with vibe 3.2.1 on Linux. The
  `$VIBE_HOME/logs/session/active/<uuid>.lock.json` lease layout is an observed
  contract, not a documented interface, so a Vibe update may require changes
  here. Vibe versions that predate the leases are covered only by the
  cwd-scoped `meta.json` fallback, which is deferred and stays ambiguous when
  two sessions share one folder. A Vibe that holds a live lease never falls
  back to that guess, so a brand-new session whose files are not written yet
  is skipped for that save rather than saved as another conversation. Headless
  `vibe -p`/`--prompt`/`--prompt-file` runs are detected but never resolved or
  resumed. `session_logging.save_dir` in `config.toml` is not read; see
  [configuration](configuration.md) for the `VIBE_SESSION_LOGGING_SAVE_DIR`
  alternative.
- **OpenCode v1 session switches**: the v1 plugin cannot see which session the
  TUI shows, so a session you switched to is only recorded once you send a
  message in it. Switch and only read, and the restore reopens the session you
  last used. OpenCode v2 tracks the session in view directly.
- **OpenCode without plugin**: If the OpenCode plugin isn't installed and the
  process was started without `-s`, only the database fallback is left. It
  matches by working directory (see the same-cwd ambiguity below); when it finds
  no session for the pane's cwd, the pane returns as a plain shell.
- **Copilot storage contract**: Copilot support relies on the live session
  writing `session-state/<uuid>/inuse.<pid>.lock`, which is not a documented
  interface. `test/copilot-contract-test.sh` pins it against the real binary;
  explicit `--session-id`/`--resume` argv remains the fallback if it changes.
- **Copilot options with spaces in their values**: `ps` shows a flattened
  command line, so a value like `--add-dir "/tmp/My Project"` cannot be told
  apart from several arguments. Since Copilot rejects positional arguments
  outright, such options are dropped from `cli_args` rather than replayed —
  the session resumes, without that flag. Values without spaces are unaffected,
  in both `--flag value` and `--flag=value` form.
- **Copilot session names**: Copilot refuses `--name` together with `--resume`,
  so a session started with `--name` is resumed without it.
- **Copilot killed with SIGKILL**: the lock is removed on graceful exit but
  survives `kill -9`. A stale lock is rejected by comparing its mtime against
  the claiming process's start time, so a recycled PID cannot resurrect a dead
  session.
- **OpenCode DB fallback (same-cwd ambiguity)**: When the plugin state file is
  unavailable and no `-s` flag was used, the save script falls back to the
  OpenCode SQLite database, matching sessions by working directory. If multiple
  sessions share the same cwd, the most recently updated one is picked — which
  may not be the correct one for that specific pane.
- **Pi session-file fallback (same-cwd ambiguity)**: Pi session lookup is cwd-
  scoped (`~/.pi/agent/sessions/--<cwd>--`). If multiple live Pi sessions share
  a cwd and look equally recent, one pane may be matched to the wrong ID.
- **Process inspection on macOS**: Uses `ps -eo pid= -o ppid=` instead of `pgrep -P`
  due to reliability issues with `pgrep` on macOS.
- **Pane matching after restore**: tmux-resurrect preserves pane indices, so the
  restore hook looks for the same session name, window index and pane index. It
  matches those three values literally against `tmux list-panes` output rather
  than handing tmux the `session:window.pane` string, because tmux's target
  grammar reserves `:` and `.` and also prefix-matches session names — a pane in
  a session called `v1.2` or `https://host/repo` would otherwise be skipped or
  resolved against a different session. The pane id that lookup returns is what
  every subsequent tmux command targets. If you manually rearrange panes between
  save and restore, the mapping may be wrong.
- **Session names containing a newline or tab**: not supported. tmux itself
  rejects both, so they cannot occur. Every other character — including `:`,
  `.` and `|` — round-trips. Note that tmux before 3.7 silently rewrote `:` and
  `.` in session names to `_`, so names that survive on 3.7 change shape on
  older versions; the sidecar records whatever tmux reports.
