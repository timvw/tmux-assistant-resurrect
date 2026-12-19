# Guidelines for AI Coding Agents

## Project overview

tmux-assistant-resurrect persists AI coding assistant sessions (Claude Code,
Cursor Agent CLI, GitHub Copilot CLI, OpenCode, Codex CLI, Pi, Oh My Pi, Grok, Antigravity CLI,
Kiro CLI, Rovo CLI, Mistral Vibe CLI)
across tmux restarts. It hooks into tmux-resurrect to save session IDs and
restore them automatically.

## Architecture

- `tmux-assistant-resurrect.tmux` -- TPM plugin entry point (sets tmux options, installs hooks)
- `hooks/` -- Native hooks/plugins for each assistant tool (write session IDs to state files).
  `hooks/rovo-session-track.sh` is the one hook users wire up by hand (in `~/.rovo/config.yml`)
- `scripts/lib-detect.sh` -- Shared library: `detect_tool()`, `pane_has_assistant()`, `posix_quote()`
- `scripts/lib-fs.sh` -- Shared library for updating a user-owned config file in place: `resolve_symlink_target()`, `file_mode_of()`
- `scripts/lib-log.sh` -- Shared log handling: `open_assistant_log()` (rotation, owner-only, retained fd 9) and `log()`, used by both hooks
- `scripts/save-assistant-sessions.sh` -- Resurrect post-save hook (process detection + session IDs + enriched fields via `extract_cli_args()`)
- `scripts/restore-assistant-sessions.sh` -- Resurrect post-restore hook (resumes assistants with CLI flags + env vars)
- `config/` -- tmux configuration snippet (used by `just install`, not TPM)
- `docs/` -- User and contributor documentation (see [Documentation](#documentation))
- `justfile` -- Developer recipes (install, uninstall, status, test); end users use TPM
- `test/` -- Docker-based integration tests with real CLI binaries

## Documentation

`README.md` is the landing page: pitch, install, usage, a short limitations
summary and a table of contents. Keep it short. Details belong in `docs/`:

- `docs/configuration.md` -- every `@assistant-resurrect-*` option and env var, state/save locations, secrets handling
- `docs/assistants.md` -- per-assistant session-ID extraction table and how each one is tracked and resumed
- `docs/troubleshooting.md` -- symptom/check table and the full limitations list
- `docs/architecture.md` -- save/restore flow, hook internals, repository layout
- `docs/design-principles.md` -- detection approach, session ID extraction, process title behavior
- `docs/walkthrough.md` -- manual save/kill/restore walkthrough with example output
- `docs/testing.md` -- how to run the test suites and benchmarks
- `docs/notes/` -- investigation notes; not user documentation

When behavior changes, update the page that owns the topic rather than adding
detail to the README. Link to a section of another page instead of repeating
it, and use relative links (`configuration.md#state-roots`) so they work on
GitHub. CI runs a link checker over all Markdown files.

## Design constraints

- **No wrapper scripts**: Do not create wrapper functions/aliases around
  `claude`, `agent`/`cursor-agent`, `copilot`, `opencode`, `codex`, or `pi`. Use
  native runtime state or hook/plugin systems instead.
- **Restore hook is the sole launcher**: Assistants must NOT be listed in
  `@resurrect-processes`. The post-restore hook handles all resuming with correct
  session IDs. Adding them to `@resurrect-processes` causes double-launch, and
  its prefix-only command matching can also mistake prompt text for a promoted
  long-lived mode; session-less relaunches therefore use the same restore hook.
- **TPM-only installation for end users**: Users install via TPM (`set -g @plugin
  'timvw/tmux-assistant-resurrect'` + `prefix + I`). The `justfile` recipes are
  for developers only.
- **Pipe delimiter in tmux format output**: tmux before 3.7 converts tabs and
  control characters in `-F` output, and does it differently per version (3.4
  emits the octal escape, 3.5a the hex escape, 3.6 an underscore), so there is
  no portable control-character delimiter to switch to. Use `|`. Because `|` is
  legal in both session names and paths, **field order is the mitigation**: put
  the one free-form field last in each `-F` string so awk can peel the
  fixed-shape fields (a pid, numeric indices, a `/dev/...` tty) off the front by
  position and take the remainder verbatim. If two free-form fields are needed,
  emit two tagged records joined on a `|`-free key rather than widening one.
  Never place a session name or path before another field. The join key must be
  `#{pane_id}`, never `#{pane_pid}`: both are `|`-free, but the kernel can hand
  a dead pane's pid to a new pane between separate `list-panes` calls and pair
  one pane's metadata with another's cwd, whereas tmux never reuses a pane id
  within a server.
- **Two-guard restore**: The restore script has two independent guards before
  injecting a resume command into a pane: (1) the pane's foreground process must
  be a known shell, and (2) the pane must not already have a running assistant
  in its process tree. Both must pass. This prevents typing into TUIs or
  double-launching. The saved cwd must also still be a directory; otherwise
  leave the pane untouched rather than resume in an unrelated fallback cwd.
- **Restore shell whitelist**: Guard 1 strips a leading `-` (login shells report
  as `-bash`, `-zsh`, etc.) then checks against a hardcoded whitelist: `bash`,
  `zsh`, `fish`, `sh`, `dash`, `ksh`, `tcsh`, `csh`, `nu`. If a user's shell
  isn't in this list, restore silently skips the pane. Update the whitelist in
  `scripts/restore-assistant-sessions.sh` if needed.

## Detection approach

Agent detection uses direct process inspection: the save script takes a single
`ps -eo pid= -o ppid= -o args=` snapshot, builds the complete parent/child map before
walking it (never assume `ps` row order), and matches only the executable token
or a script directly launched by a known runtime against assistant binary names
via `detect_tool()` in `scripts/lib-detect.sh`. Never match assistant-looking
path arguments elsewhere in a command line; `vim /tmp/claude` is not Claude.

Session ID extraction uses tool-native mechanisms (state files, process args,
JSONL lookup, SQLite database) -- this is infrastructure plumbing, not heuristic
classification. Both Claude and OpenCode overwrite their process titles, but
on macOS arm64 (v2.1.44+) process args are still visible via `ps -eo args=`.
State files and database queries remain the primary extraction methods, with
process args as a reliable fallback.

## Key conventions

- All scripts use `set -euo pipefail`
- State files go to `$TMUX_ASSISTANT_RESURRECT_DIR` (default:
  `$HOME/.local/state/tmux-assistant-resurrect`), resolved *only* through
  `assistant_state_dir()` in `scripts/lib-detect.sh`. Never inline the path or
  add an environment variable to it: the hooks and the save script resolve it in
  different process environments, so anything they can disagree about silently
  loses session IDs (issue #65). `hooks/opencode-session-track.js` and
  `hooks/opencode2/tui.js` carry the unavoidable JavaScript copies;
  `test/state-dir-unit-tests.sh` pins each of them to the shell one. The pre-#65 locations are enumerated by
  `legacy_assistant_state_dirs()` as a *set*, not re-derived from the old
  expression: that expression is the thing that resolved differently on either
  side, so evaluating it once in the save script would migrate only the users who
  were never broken.
- Create that directory only through `ensure_assistant_state_dir()`, never with a
  bare `mkdir`. It exists because the obvious spellings are all wrong once the
  path is three levels under `$HOME`: `mkdir -p -m 0700` applies the mode to the
  deepest directory only (SC2174) *and* fails outright on Git Bash, taking the
  whole save down with it under `set -e`; `mkdir -p` plus `chmod 700` leaves a
  window at the umask default, follows a symlink left at the path, and resets a
  mode the user chose, on every save. The leaf is created under a scoped umask
  and an existing directory is left alone. `hooks/opencode-session-track.js`
  mirrors this, with the extra Node trap that `mkdirSync`'s `mode` applies to
  *every* level `recursive` creates.
- State files contain the full tool-provided context (merged from hook stdin /
  plugin events) plus plugin metadata (`tool`, `ppid`/`pid`, `timestamp`, `env`).
  The Claude hook merges Claude's entire SessionStart JSON; the OpenCode plugin
  captures the full Session object. The save script reads `session_id`, `model`,
  and `env` from state files and `cli_args` from `ps` process args. The restore
  script uses `cli_args` to reconstruct the original CLI invocation and restores
  user-configured env vars (from `@assistant-resurrect-capture-env`) as a command
  prefix.
- The `env` object in state files captures `TMUX_PANE` and `SHELL` by default,
  plus user-configured vars via `@assistant-resurrect-capture-env` tmux option
  (space-separated list, set in tmux.conf)
- For assistants **without** a hook/plugin (Copilot, Codex, Pi, Oh My Pi, Grok) there is
  no state file to read `env` from, so `save-assistant-sessions.sh` captures the
  configured vars directly from the live process: `read_process_env()` reads
  `/proc/<pid>/environ` (Linux/WSL only; returns `null` where `/proc` is absent,
  e.g. macOS) and `merge_process_env()` merges those over any hook-captured
  values with the **process winning**. Only vars listed in
  `@assistant-resurrect-capture-env` are read, and both call sites in the save
  script (`resolve_pane_candidates` and `emit_session`) apply the merge. macOS
  cannot read another process's env unprivileged, so hookless tools capture no
  env there — document the shell-profile / `tmux set-environment` workaround
  instead.
- State-root overrides (`COPILOT_HOME`, `CODEX_HOME`, `GROK_HOME`, `KIRO_HOME`,
  OpenCode's `XDG_DATA_HOME`) are resolved through one helper each
  (`copilot_session_state_dir()`, `codex_home()`, `opencode_data_home()`,
  `grok_home()`, `kiro_home()`), never inlined. Each prefers the candidate
  process's own value read via `_process_env_var()` from `/proc/<pid>/environ`
  (Linux/WSL), then the hook's environment, then the documented default: a tmux
  hook does not inherit the shell profile, so the hook-side value alone is not
  enough. `ASSISTANT_PROC_ROOT` is the test seam for the `/proc` root.
- Those roots are also **pinned on restore**, the same way for every tool.
  `state_root_var()` / `state_root_default()` in `scripts/lib-replay.sh` are the
  one table; `pinned_state_root()` records the resolved root as `state_root`
  when it is not the default, and restore prepends `VAR=<root>` (unmasked: a
  derived path, not a secret). A `drop-env` naming that variable skips the pane
  (it would select a different conversation); `@assistant-resurrect[-<tool>]-pin-state-root off`
  lets the pane's environment decide instead. Legacy `copilot_home` is still read.
- Copilot exposes a PID-specific active-session signal: the live session writes
  `$COPILOT_HOME/session-state/<uuid>/inuse.<pid>.lock` (content = the same PID).
  Resolve it with a single glob — no `/proc`, no `lsof`, no platform branch, and
  it behaves the same on Linux, WSL and macOS. (Native Windows is not a host for
  this plugin at all: tmux has no Win32 port, so there is nothing to hook into.)
  `COPILOT_HOME` replaces the whole `~/.copilot` path, same convention as
  `GROK_HOME`. An in-process `/resume` can leave more
  than one valid lock for the same PID, so the newest valid lock is authoritative.
- The lock alone is not enough: it appears at TUI startup, but Copilot writes
  `<session-state>/<uuid>/session.db` only once the conversation has content,
  and only such a session is resumable (`--resume` on an empty one exits with
  "No session, task, or name matched"). The save hook gates on `session.db` so
  restore never replays a command that errors in the pane. This costs no process
  inspection: the lock already identified the directory, so the gate is a plain
  file test. Do not confuse it with `session-store.db`, which sits at the root of
  `COPILOT_HOME`, is shared by every session, and cannot identify one.
- Testing that gate unauthenticated only reaches the negative half: a container
  session never gains content, so `session.db` never appears. The contract test
  asserts that half; `run-tests.sh` touches the file to stand in for "the user
  typed something". The positive half needs a real login and is verified by
  `test/copilot-e2e-authenticated.sh`.
- Session lookup helpers may legitimately find no ID. Every `get_<tool>_session`
  command substitution in the resolver and compatibility emitter must be
  explicitly non-fatal (`|| true` inside the substitution), because a failed
  bare command-substitution assignment triggers `set -e` in supported Bash
  versions.
- Claude's last-resort transcript lookup mirrors Claude Code's project-key
  function: replace each non-ASCII-alphanumeric JavaScript UTF-16 code unit
  with `-`; if the result exceeds 200 characters, keep the first 200 and append
  `-` followed by the absolute signed 32-bit string hash in base36. It considers
  only non-empty, regular UUID-named JSONL files immediately under that project
  directory. IDs
  reserved by any candidate's PID-specific state/argv and IDs already emitted
  for another pane are excluded. Older transcripts remain eligible so an idle
  resumed session can still be recovered. The lookup is cwd-scoped rather than
  PID-specific, so keep it deferred until every candidate's state file and argv
  have had a chance to resolve.
- Copilot accepts **zero** positional arguments, which makes flattened argv
  fatal rather than merely lossy: `--add-dir "/tmp/My Project"` reaches `ps` as
  three tokens, and replaying the tail makes Copilot exit with "too many
  arguments". `_copilot_drop_flattened_values()` drops any option whose value
  arrived split, exempting variadic options (`--allow-tool[=tools...]`), whose
  several tokens round-trip correctly. It must run *before* the session-flag
  strippers, which consume only one token and would strand the rest. Two
  non-obvious cases: after an **equals-form** option (`--name=my feature`) even a
  single trailing bare token is a lost fragment, because the `=` already bounded
  the value — and that beats the variadic exemption, since
  `--deny-tool='shell(git push)'` flattens the same way; and the word-split runs
  under `set -f`, since argv is data and `--allow-tool '*'` must not be expanded
  against the hook's cwd. If a restriction cannot be reproduced exactly, all
  Copilot replay flags are dropped and restore uses a bare resume; keeping any
  remaining grant or MCP-enablement flag could silently widen permissions.
- Claude has the same flattened-argv problem with the opposite constraint: it
  **does** accept a positional prompt, so `--model opus my prompt` is genuinely
  ambiguous once `ps` has joined it, and Copilot's "a bare run must be a lost
  value" rule cannot be transplanted. `_claude_args_from_exact_argv()` therefore
  reads `_exact_argv()` (the same `/proc/<pid>/cmdline` reader Copilot uses,
  generalised over the tool name) and settles both questions exactly: an option
  whose value contains whitespace is unrepresentable in a whitespace-joined
  `cli_args` and is dropped, and the first genuine positional is truncated
  without taking a following option with it. `_exact_argv()` must keep its
  internal stream NUL-delimited: newline is legal inside one argv element, and
  translating both boundaries to newline can fabricate a flag such as
  `--dangerously-skip-permissions`. If a Claude restriction (`--disallowedTools`,
  `--tools`, `--setting-sources`, `--settings`, or `--permission-mode`) cannot
  be represented, drop every replay flag so a surviving grant cannot silently
  widen permissions. Claude's variadic options must keep consuming exact argv
  elements until the next flag; otherwise only the first denied tool survives.
  Optional-value options must leave a following flag for the next iteration.
  macOS keeps the flattened path, where a `*-file` value is still cut at its
  first space.
- `--attachment` is stripped unconditionally for Copilot: restore always resumes
  interactively and Copilot refuses it there ("only supported in non-interactive
  prompt mode"). The `--prompt`/`--interactive` truncation only reaches flags
  written *after* the prompt, so position-independent stripping is required.
  Verified against 1.0.78 — `--silent`, `--share`, `--share-gist` and
  `--enable-memory` resume without complaint and are deliberately left alone.
- Two Copilot options are **hidden from `--help`** yet refused alongside
  `--resume`: `--worktree`/`-w` and `--cloud`. Flag discovery can never learn
  them, so they are stripped from a static list. Re-check that list when
  Copilot's experimental surface changes.
- The deprecated `--config-dir <path>` relocates the whole state root per
  process (verified on 1.0.78: the lock lands there and nothing under
  `~/.copilot`), so `copilot_session_state_dir()` takes the candidate's argv and
  prefers it over `COPILOT_HOME`. The resolved root is saved as `state_root`
  (when not the default) and restored through `COPILOT_HOME`, including paths whose quoting `ps`
  flattened and process-only values read from `/proc`.
- Discovery caches live in shell variables and every caller runs inside a `$()`
  subshell, so a cache written there is discarded. `_warm_session_discovery()`
  must therefore call `_tool_help` **directly** in the parent shell, and any new
  helper that parses `--help` needs a `SESSION_EXTRA_WARM_<tool>` entry.
  Otherwise `<tool> --help` re-execs once per pane on every save.
- Log files go to `assistant-{save,restore}.log` in tmux-resurrect's save dir
  (resolved by `resurrect_data_dir` in `lib-detect.sh`; truncated to 500 lines per
  run) and are opened only through `open_assistant_log()` in `scripts/lib-log.sh`. Sidecars, state files, and logs contain session/environment data: create
  them owner-only, publish JSON atomically, use unpredictable same-directory
  temporary files, and never append through a symlinked log path.
- Process inspection uses `ps -eo pid= -o ppid=` (not `pgrep -P` -- unreliable on macOS)
- Agent detection matches binary names via `case` patterns in `detect_tool()`
- Hook install uses two-phase matching: **exact equality** (`== $cmd`) to detect
  whether the current-path hook is already installed, and **substring match**
  (`contains("claude-session-track")`) to clean up stale copies left by path
  changes (e.g., Nix rebuilds). Cleanup runs when the current hook is missing OR
  stale copies exist. The `// ""` null-coalescing on `.command` prevents crashes
  on hook entries that lack a `.command` field (e.g., URL-type hooks), and
  `.hooks` is null-coalesced before mapping to handle entries with missing/null
  hooks arrays
- Hook commands for a plugin installed under `$HOME` are persisted as
  `bash "$HOME"'/rest/of/path.sh'`, not as the expanded path. `settings.json` is
  commonly tracked in a dotfiles repo, and an expanded path embeds `$HOME`, which
  differs across machines -- different usernames, and `/Users` vs `/home` between
  macOS and Linux -- so the two-phase matching rewrites it on every tmux start.
  Only `$HOME` sits in double quotes; the remainder is single-quoted and adjacent,
  so the shell concatenates them and a `$`, backtick, `$(...)` or `"` in the
  install path stays literal. A naive `bash "$HOME/..."` would execute it.
  Installs outside `$HOME` (Nix store, system-wide) have no portable prefix and
  keep the single-quoted absolute path; both forms therefore share exactly one
  limitation, a single quote in the install path (unlikely with TPM).
  Substituting only `$HOME` is deliberate -- it is the one
  variable guaranteed to be set in the hook's environment (Claude Code resolved
  `~/.claude/settings.json` through it), and a second candidate prefix such as
  `$XDG_CONFIG_HOME` would make the stored value depend on which machine ran the
  install, reintroducing the churn
- Quote every value typed into a pane with `shell_quote()` from `lib-detect.sh`,
  passing the pane's shell: csh/tcsh expand `!` inside single quotes, fish reads
  `\\` and `\'` as escapes there, and Nushell needs a raw string. `posix_quote()`
  is the bash/zsh/sh/dash/ksh form it falls back to; call it directly only for a
  line a POSIX shell will read (a tmux hook, `eval`).
- The sidecar JSON (`assistant-sessions.json`) entries include enriched fields:
  `model` (from state file or `--model` in args), `cli_args` (from `ps` args
  with binary name and session/resume args stripped), `env` (from state file),
  `state_root` for the tool's non-default state root (legacy sidecars carry
  Copilot's as `copilot_home`, still read on restore), and `session_name` /
  `window_index` / `pane_index` (the pane's address as separate values). All are
  optional for backward compatibility.
- Vouched session-less commands live in the sibling `.relaunch` array, never in
  `.sessions`. Its `cmd` is only an exact lookup key; restore executes the
  matching line from the user-owned voucher file. The shape filter only feeds
  the advisory candidates ledger and must never authorize a relaunch. The
  `relaunch-add` hazard list is likewise advisory-only and must never be read by
  save or restore.
- **Never hand a `session:window.pane` string to tmux as a target.** It is a
  display label, not an address: tmux's target grammar reserves `:` and `.`,
  session names may contain both (3.7 keeps them; 3.4-3.6 rewrote them to `_`),
  and tmux prefix-matches session names, so a bad target does not merely fail —
  it can resolve to the *wrong* session. `-t '=name'` does not help, because the
  grammar splits the string before the exact-match flag applies. Resolve the
  pane once via `resolve_tmux_pane_id()` in `lib-detect.sh`, which matches the
  three parts literally against `tmux list-panes` output, and target the `%N` it
  returns from then on. Pane ids are unique only within one tmux server
  lifetime — exactly the boundary this plugin crosses — so they are resolved at
  restore time and never persisted.
- `.sessions[].pane` must keep the joined form regardless: it is what
  `strip_assistant_pane_contents()` matches against tmux-resurrect's archive
  member names. Add fields alongside it; do not repurpose or drop it.
- `extract_cli_args()` in `save-assistant-sessions.sh` strips per-tool session
  args: Claude `--resume[= ]<id>`, Copilot session selectors (including
  `--name`, which Copilot refuses to combine with `--resume`) and initial-prompt
  `--prompt`/`--interactive` plus trailing argv, OpenCode `--session[= ]<id>` and `-s <id>`,
  Codex `resume <id>`, Pi `--session[= ]<id>`, Grok `--resume`/`-r`/`--session-id`/
  `--continue`. Returns normalized whitespace-trimmed string. (Grok's restore
  ignores the result — see `restore-assistant-sessions.sh` — but the field is
  still populated for the sidecar JSON.)
- Replay exclusions live in `scripts/lib-replay.sh`, shared by save and restore.
  `@assistant-resurrect-drop-flags` and `@assistant-resurrect-drop-env` are
  independent; `@assistant-resurrect-<tool>-drop-{flags,env}` extend the global
  lists. Drop wins over capture, including inherited child-process environment,
  but must not mutate the pane shell's environment. Apply flag rules before
  exact-argv restriction sanitization and after establishing the flattened
  prompt boundary. Never let removal turn a quoted value or prompt into a flag.
  Dropping `--model` must suppress metadata reconstruction too. Preserve the
  necessary resume selector. Vouched session-less argv stays exact.
- The restore script only restores env vars listed in
  `@assistant-resurrect-capture-env` (not `tmux_pane` or `shell`), prepended
  as `VAR='val'` prefix to the resume command

## Upstream assumptions to verify

These assumptions were derived from reading upstream source code. If behavior
changes after an upgrade, check the relevant source to confirm.

| Assumption | Why it matters | Where to verify |
|-----------|---------------|----------------|
| **Claude sets `process.title = 'claude'`** | Node.js sets the process title, but on macOS arm64 (v2.1.44) `ps -eo args=` still shows full args (e.g., `claude --dangerously-skip-permissions`). The save script's `extract_cli_args()` relies on this. If a future version hides args, `cli_args` will be empty and restore falls back to bare `<binary> <resume_arg>`. | Run `ps -eo args=` on a running Claude process; Claude Code source: search for `process.title` |
| **Cursor `sessionStart` includes a stable `session_id`** | The Cursor hook maps the exact conversation to the owning `agent` / `cursor-agent` PID; `--resume <id>` restores it. The same user hook also fires in Cursor Desktop, so the ancestry check must reject non-CLI processes. | Cursor Hooks and CLI parameter docs; run a CLI session and inspect `cursor-<pid>.json` |
| **Cursor launchers expose `--use-system-ca <package>/index.js` before user argv** | These runtime-only tokens must be removed before `extract_cli_args()` drops positional prompts, otherwise all real user options after `index.js` are lost. | Run `ps -eo args=` on the current `agent` and `cursor-agent` installer symlinks |
| **Claude transcript project keys use ASCII replacement plus a 200-character hash cap** | The cwd-scoped last-resort resolver must name the same `~/.claude/projects/<key>` directory for underscores, Unicode, astral characters, and long paths. | Claude Code source: `L1o()` / `GV()` project-key helpers; inspect a transcript directory created from an edge-case cwd |
| **Copilot writes `<session-state>/<uuid>/inuse.<pid>.lock`** | Primary PID-to-session mapping for bare launches and in-process `/resume`; avoids same-cwd ambiguity and stale npm-loader argv. Undocumented upstream, hence the contract test | `test/copilot-contract-test.sh` asserts it against the real binary; manually, `ls ~/.copilot/session-state/*/inuse.*.lock` while Copilot runs |
| **Claude hook spawns intermediate `sh -c`** | `$PPID` in the hook is NOT Claude's PID; hooks walk the process tree via `find_claude_pid()` (max 5 levels) | Run `ps -eo pid= -o ppid= -o args=` while a hook is executing |
| **Claude hides `--system-prompt-file` and `--append-system-prompt-file` from `--help`** | Both are accepted, but neither appears in the option list -- they are named only in the prose of `--setting-sources`. `_discover_option_value_flags()` therefore cannot see them, and only `OPTION_VALUE_FLAGS_FALLBACK_claude` pins them as value-taking. Read as booleans, the path becomes the first positional and `_drop_positional_args()` discards it along with the whole tail; restore then replays a bare flag and claude consumes the next one as its filename. If a future release documents them, discovery covers it and the fallback entries become redundant rather than wrong | `claude --help \| grep -- '--system-prompt-file'` -- currently no match in the option list; `test/save-hardening-unit-tests.sh` pins the resulting behaviour |
| **OpenCode plugins run in-process** | `process.pid` in the plugin IS the opencode binary's PID; state file is keyed by this PID | OpenCode source: search for `await import(` in the plugin loader (approx. `packages/opencode/src/plugin/index.ts` -- path may move) |
| **OpenCode 2 server plugins run in a shared background server** | `process.pid` there is the server's, not a pane's, so the V2 tracker is the TUI part of a plugin (`hooks/opencode2/tui.js`), which runs in the pane's `opencode` process | `bash test/opencode2-tui-contract-test.sh /path/to/v2/opencode` asserts the state file is keyed by the pane's PID |
| **OpenCode 2 emits no event when the displayed session changes** | Switching tabs or returning to the home screen is invisible to `context.data.listen`, so `hooks/opencode2/tui.js` also polls `context.ui.router.current()` once a second | Subscribe to all events in a TUI plugin and press `alt+up` between two session tabs |
| **OpenCode 1.19 calls a plugin's `setup` as well as `server`** | A default export with both is called twice by 1.19, with a `setup` context that has no tool or session API. OpenCode 1 loads only plugin *files*, so the V2 tracker directory is never seen by it | `test/opencode-plugin-contract-test.py` starts V1 with the V2 tracker directory present |
| **OpenCode Go binary overwrites process title** | `-s <id>` is NOT visible in `ps`; plugin state file or SQLite DB are the reliable sources | Run `ps -eo args=` on a running `opencode -s <id>` process |
| **OpenCode SQLite DB** at `$XDG_DATA_HOME/opencode/opencode.db` (default `~/.local/share`; resolved by `opencode_db_file()`, process value first) | Fallback session ID extraction when plugin state file and args are unavailable; matches by cwd + most recent `time_updated` | Check DB schema: `sqlite3 ~/.local/share/opencode/opencode.db ".schema session"` |
| **Codex writes `$CODEX_HOME/session-tags.jsonl`** (default `~/.codex`; resolved by `codex_home()`, process value first) | Primary session ID source for Codex (PID → session mapping) | Run Codex and check `cat ~/.codex/session-tags.jsonl` |
| **Pi session files live in `~/.pi/agent/sessions/--<cwd>--/*.jsonl`** | Primary session ID source for Pi when `--session` is absent in args; save script reads header `type=id/cwd/timestamp` and scores candidates by process lifetime + mtime | Run Pi and inspect `~/.pi/agent/sessions`, verify first JSONL line has `{"type":"session","id":"..."}` |
| **grok writes `~/.grok/active_sessions.json`** | Primary session ID source for Grok: an array of `{session_id, pid, cwd, opened_at}` for every live session, updated on open/close. `get_grok_session()` looks up by PID (works even for a bare `grok` with no args); `-r`/`--resume <uuid>` in process args is the fallback. `GROK_HOME` overrides the `~/.grok` base. | Run `grok`, then `cat ~/.grok/active_sessions.json`; confirm each running `grok` PID appears with its `session_id` |
| **kiro-cli writes a per-session lock `{"pid":N,"started_at":"<RFC3339>"}`** under `$KIRO_HOME/sessions/` (default `~/.kiro`; resolved by `kiro_home()`, process value first): `cli/<uuid>.lock` + `cli/<uuid>.json` (default TUI, v2 engine; held by the `kiro-cli-chat acp` descendant) or `<workspace-hash>/sess_<uuid>/.lock` + `session.json` (`--v3`; held by the `bun` TUI descendant) | Primary session ID source for Kiro. `get_kiro_session_from_lock()` matches the lock `pid` against the pane's process tree, requires the metadata file, and ignores locks that predate the process. `kiro-cli chat --resume-id sess_<uuid>` selects the v3 engine on its own, so restore uses one command for both layouts. The classic UI (`--classic`/`--legacy-ui`) writes no lock and is unsupported. Undocumented upstream; verified with kiro-cli 2.22.0 | Run `kiro-cli` and `kiro-cli --v3`, then `ps -eo pid,ppid,args` and `find "${KIRO_HOME:-$HOME/.kiro}/sessions" \( -path '*/cli/*.lock' -o -path '*/sess_*/.lock' \) -exec grep -H . {} +` (not a bare `-name '*.lock'`: `--v3` also writes `<workspace-hash>/.index/.lock` with the same PID, which the save hook skips) |
| **Vibe writes a per-session active lease `$VIBE_HOME/logs/session/active/<uuid>.lock.json`** (`{"process_id":N,"session_id":"<uuid>",...}`, default `~/.vibe`; resolved by `vibe_home()` / `vibe_session_dir()`, process value first; `VIBE_SESSION_LOGGING_SAVE_DIR` relocates the whole session dir; the config.toml `session_logging.save_dir` equivalent is not read) | Primary session ID source for Vibe: `process_id` is the `vibe-app-server` child of the pane's `vibe`/`vibe-rs`, so `get_vibe_session_from_lock()` matches it against the pane's process tree and ignores leases that predate the process. `--resume <id>` accepts the full UUID or its 8-hex prefix. Undocumented upstream; verified with vibe 3.2.1 | Run `vibe` (bare, `--continue`, `--resume <id>`), then `ps -eo pid,ppid,args` and `cat "$VIBE_HOME"/logs/session/active/*.lock.json` |
| **Rovo hook stdin carries `session_id`** (a UUID) for `on_session_start`, `on_user_prompt` and `on_complete` | `hooks/rovo-session-track.sh` keys `rovo-<pid>.json` on the owning `rovo` PID and records only that UUID, never prompt text. Observed with Rovo 202612.18.1 by the #152 author; third-party integrations report the envelope as `{session_id, transcript_path, cwd, timestamp, hook_event_name, attributes}`. No official Atlassian reference exists for the standalone `rovo` hook payload | Add the hook, run `rovo`, finish a turn, then `cat "$TMUX_ASSISTANT_RESURRECT_DIR"/rovo-*.json` |
| **Rovo may keep a hook's stdin open, and may disable a hook that exits non-zero** | Third-party reports, not confirmed upstream. The hook therefore never waits for EOF (`read -t` with a deadline of two to three seconds, stopping at the first complete JSON document) and forces exit status 0 from an EXIT trap on every path, including a failed final `mv`. Do not reintroduce `jq -s` on raw stdin or a fatal command after the trap. On bash 3.2 an unterminated payload on a still-open stdin is dropped on timeout (fail closed) | Point an event at `sh -c 'cat >/tmp/p; echo done >>/tmp/p'` and see whether `done` appears; point one at `exit 1` and check `event_hooks.log` |
| **Rovo runs only the first command of an event** | Third-party reports (agent-monitor, citing Atlassian Labs); not in official docs. `docs/assistants.md` therefore documents it as a limitation and recommends the hook be an event's only command, or be called from the user's own single wrapper command | Configure two commands for one event and check which appear in Rovo's `event_hooks.log` |
| **Rovo persists sessions as `~/.rovo/sessions/<uuid>/` with a non-empty `session_context.json` and a `metadata.json` whose top-level `workspace_path` equals the pane cwd** | `get_rovo_session()` requires all three before saving a UUID, resolving the root only through `rovo_sessions_dir()`. Atlassian documents `~/.rovodev/sessions/` (`session_context.json`, `metadata.json` with "title, workspace, and fork information") for the ACLI extension, relocatable with `sessions.persistenceDir`; the standalone `~/.rovo` layout and the `workspace_path` key are observed. A relocated store (`persistenceDir`, `--config-file`) is not read: the pane is skipped (fail closed). Literal path comparison: a symlinked cwd spelled differently is skipped too | `jq . ~/.rovo/sessions/*/metadata.json` from a pane whose cwd you know |
| **`rovo run --restore <uuid>` resumes a specific session** | The restore command. Officially documented for `acli rovodev run --restore [session ID]`; for the standalone CLI verified by the #152 author on 202612.18.1. A bare `--restore` restores the newest session in the cwd and is never used | `rovo run --restore <uuid>` in the session's workspace |
| **Rovo's argv[0] is `rovo`, or the standalone launcher execs `.../rovo/generations/<version>/atlassian_cli_rovodev`** | `detect_tool()` (shell and AWK) matches both; the bare `atlassian_cli_rovodev` basename alone is not matched because the ACLI extension uses it too | `ps -eo pid,ppid,args` with `rovo` running |
| **Rovo launch flags accepted by detection**: `--restore`/`--resume [<uuid>]`, `--model <m>`, `--config-override <json>`, `--verbose`/`--no-verbose`, `--interactive`/`-i`, `--yolo`, `--disable-permission-checks` | Anything else — a positional prompt, `--web`, `--worktree`, `--config-file`, subcommands such as `acp`/`serve`/`auth` — makes `detect_tool()` return nothing (fail closed). Official docs list `--worktree`, `--web`, `--restore`, `--yolo` and `--config-file` for `acli rovodev run`; the rest come from the #152 author's `rovo run --help` on 202612.18.1. `--worktree` stays rejected: the session's workspace is the worktree, not the pane cwd, and `--restore` in the pane cwd would not re-enter it. `--config-file` can relocate the session store. No flag is replayed on restore | `rovo run --help` |
| **`on_session_start` may not fire for `rovo run --restore <uuid>`** | Unverified. To cover the window after a tmux restore before any hook has fired for the new PID, `get_rovo_session()` falls back to the UUID in the process's own `--restore <uuid>` argv. The hook state still wins once present, because an in-process session switch makes the launch argument stale | Restore a pane, then `ls "$TMUX_ASSISTANT_RESURRECT_DIR"/rovo-<newpid>.json` before typing anything |
| **tmux-resurrect pane content archive** layout: `./pane_contents/pane-{session}:{window}.{pane}` inside `pane_contents.tar.gz` | `strip_assistant_pane_contents()` removes assistant pane files from this archive to prevent stale TUI flash on restore. The filename shape is dictated by upstream, so `.sessions[].pane` has to keep the joined `session:window.pane` form to match it — this is the one place that string is correct to use, and it is a filename, never a tmux target | tmux-resurrect source: `scripts/helpers.sh:pane_contents_file()` |
| **tmux >= 3.7 permits `:`, `.` and `\|` in session names** | 3.4-3.6 silently rewrote `:` and `.` to `_`, so saved pane labels change shape across that boundary; only TAB and NEWLINE are rejected outright. This is why a saved label cannot be parsed or used as a target (issue #66) | `tmux new-session -d -s 'a:b.c\|d'; tmux list-sessions -F '#{session_name}'` |

## Platform gotchas

These are hard-won lessons. Do not "simplify" them away.

| Gotcha | Details |
|--------|---------|
| **macOS `pgrep -P` is unreliable** | Silently misses child processes. Always use `ps -eo pid= -o ppid=` with awk |
| **procps-ng 3.3.x splits `ps -o` lists differently** | `-o pid=,ppid=` is one `pid` column headed `,ppid=` on Amazon Linux 2 / RHEL 7, so every row is a bare pid and detection finds nothing. Give each field its own `-o` (`ps -eo pid= -o ppid= -o args=`); `test/save-hardening-unit-tests.sh` rejects the comma form |
| **tmux < 3.7 mangles delimiters** | Tabs become underscores; control characters are escaped differently per version (3.4 octal, 3.5a hex, 3.6 underscore), so no control character is a portable delimiter. Use `|` (plain pipe), and order the `-F` fields so the free-form one is last — `|` is legal in both session names and paths |
| **`printf %q` breaks fish shell** | Not POSIX. Use `shell_quote()` (single-quote wrapping, with the embedded-quote escape each shell accepts) instead |
| **`${var//pat/rep}` with quotes or backslashes in `rep`** | An inline replacement holding an escaped quote is not portable, and neither is an unquoted variable. bash 3.2 keeps the backslashes of an escaped replacement (`${v//\'/\'\"\'\"\'}` turned `it's` into `it\'"\'"\'s`), and bash 5.2+ rescans an unquoted `$rep` (`patsub_replacement`: `&` is the match, `\\` collapses). Put the replacement in a variable and quote it, in an unquoted assignment: `v=${v//\'/"$rep"}`. See `posix_quote()` |
| **`\|\| continue` inside `$()` runs in the subshell** | `continue` executes but only affects the subshell, not the outer loop. Place `\|\| continue` outside the `$()` |
| **`kill -0 0` succeeds** | Checks current process group, not PID 0. Always validate PIDs are numeric and > 1 before `kill -0` |
| **npx wrapper chains** | `npx opencode` spawns npm → sh → node → opencode (4+ levels). Use `wait_for_descendant()` (full tree walk) not `wait_for_child()` (direct children only) |
| **`tmux-resurrect execute_hook()` uses `eval`** | Hook stdout goes to the active pane. Log to stderr only |
| **`process.title` vs `ps` args** | Claude Code sets `process.title = 'claude'` (Node.js), but `ps -eo args=` still shows full command line on macOS arm64 v2.1.44. This may not hold on Linux or future versions. `extract_cli_args()` degrades gracefully to empty string |
| **Claude `permission_mode` not in SessionStart hooks** | Claude Code v2.1.44 passes `undefined` for `permission_mode` in `executeSessionStartHooks`. The save script works around this by extracting `--dangerously-skip-permissions` from `ps` args via `extract_cli_args()` |

## Testing

Tests run in Docker with real CLI binaries (`@anthropic-ai/claude-code`,
`@github/copilot`, `opencode-ai`, `@openai/codex`,
`@earendil-works/pi-coding-agent`). No API keys are needed.

Copilot is covered at three layers, because a hermetic test that fabricates the
artifact it then looks for cannot notice upstream changing the layout:

| Layer | File | Catches |
|-------|------|---------|
| Contract | `test/copilot-contract-test.sh` | upstream changing the on-disk contract we depend on |
| End-to-end | `test/run-tests.sh` Test 2/3, real binary | save/restore wiring against reality |
| Hermetic | `test/copilot-unit-tests.sh` | lock integrity, stale locks, argv fallback, `extract_cli_args` |
| Authenticated | `test/copilot-e2e-authenticated.sh` | whether a real conversation actually comes back |

Pane target resolution is layered the same way, for the same reason -- a
hermetic test that fabricates a `list-panes` table cannot notice tmux changing
what it emits or what it accepts:

| Layer | File | Catches |
|-------|------|---------|
| Contract | `test/tmux-target-contract-test.sh` | tmux changing session-name handling or its target grammar (needs tmux >= 3.7; skips below) |
| End-to-end | `test/run-tests.sh` `hostile_session_names` | save/restore wiring for a `\|` name; `:`/`.` names when tmux keeps them |
| Hermetic | `test/target-resolution-unit-tests.sh` | `split_pane_target` / `match_pane_id` parsing, on every platform; plus static guards on the save hook's three `-F` record shapes |

The static guards in the hermetic suite pin the tmux producer's side of the
contract -- the join key and field order in the `-F` strings the save hook
hands to `list-panes` -- while other fixtures in the same suite exercise the
standalone awk consumer directly. They pin the join key to `#{pane_id}` and
keep each record's free-form field last. Swapping the key back to
`#{pane_pid}` looks harmless and these consumer-only fixtures would not
notice it -- see the pipe delimiter rule at the top of this file.

Grouped membership has a real-tmux contract in
`test/grouped-session-contract-test.sh` (including renamed group-name reuse,
linked-window indices, multiple groups, and pipe names). The separate
`test/grouped-session-lifecycle-test.sh /path/to/tmux-resurrect` runs upstream
save/restart/restore with a recording CLI fixture. It proves stock grouped
restore works, then explicitly reaps the clone before the assistant hook to
reproduce the missing-clone condition; it does not establish the ordering of
any user's attach script or test an authenticated conversation. Both own their
sockets. For reproducible lifecycle runs, use tmux-resurrect commit
`cff343cf9e81983d3da0c8562b01616f12e8d548`.

**Run the authenticated test after touching Copilot session discovery**
(`GH_TOKEN=$(gh auth token) just test-copilot-e2e`). It is the only layer that
can tell a resumable session from an unresumable one: unauthenticated Copilot
still creates a session directory and lock, so a lookup returning a UUID that
`--resume` rejects looks exactly like a correct one. That blind spot already
shipped one bug. It cannot run in CI — fork pull requests cannot read secrets.

The contract and end-to-end layers need **no authentication**: Copilot creates
the session directory and its lock before the auth check runs. Launch it in the
integration test with *no* session selector, so the UUID exists only in the lock
and a regressed lookup cannot be masked by the argv fallback.

CI covers three platforms. The Docker suites (bash 5 and bash 3.2) run on Linux
and are the only place the hermetic suites meet bash 3.2, so `run-tests.sh`
invokes them itself rather than leaving them to the macOS job alone;
a `macos-latest` job runs the hermetic suites plus the real-binary Copilot
contract suite and the tmux target contract suite -- it is also the only job
with a tmux new enough (brew, >= 3.7) to keep `:` and `.` in a session name,
so the issue #66 cases are unreachable anywhere else -- because every BSD path — `stat -f`, the `ps -o etime=`
process-start fallback, and the flattened-argv heuristic that exists only
because `/proc/<pid>/cmdline` is unavailable — is otherwise exercised nowhere but
a contributor's laptop; and a `windows-latest` canary runs the hermetic suites
under Git Bash to catch Linux-isms, without implying Windows is supported.

```bash
# Run the full test suite in Docker
just test

# Hermetic suites (no Docker, no tmux, no assistant binaries)
just test-targets                  # saved-pane target resolution
just test-grok
just test-kiro
just test-copilot
just test-save-hardening           # save/process detection and file safety
bash test/replay-policy-unit-tests.sh  # argument/environment exclusions
python3 test/claude-replay-contract.py # real Claude + local test API, no credentials
just test-restore                  # restore validation, quoting, failure isolation
just test-plugin-hardening         # hooks, installers, and Python helpers

# Real tmux, own socket; skips without tmux or below tmux 3.7
just test-tmux-contract

# Manual debugging on a live system
just save                          # trigger a save manually
just status                        # check installation status
just clean                         # remove stale state files
cat ~/.local/share/tmux/resurrect/assistant-sessions.json | jq .   # XDG default; see resurrect_data_dir
cat ~/.local/share/tmux/resurrect/assistant-save.log
cat ~/.local/share/tmux/resurrect/assistant-restore.log
```

### Test infrastructure notes

- Hermetic suites share `test/lib-assert.sh` (`pass`, `fail`, `skip`,
  `assert_eq`, `assert_contains`, and the `PASS`/`FAIL`/`SKIP` counters).
  Source it as `"$REPO_DIR/test/lib-assert.sh"`, not via `SCRIPT_DIR`: sourcing
  the scripts under test overwrites `SCRIPT_DIR`. `run-tests.sh` keeps its own
  JUnit-emitting helpers, and the real-tmux lifecycle tests keep abort-on-first-
  failure ones; do not add a fifth copy elsewhere.
- Every hermetic suite is invoked directly by `run-tests.sh` and by the macOS
  and Windows CI jobs; a suite must never be reached only by being nested
  inside another suite, or a platform silently loses it.
- Restore tests assert on `assistant-restore.log`, which the hook writes before
  `just restore` returns; do not reintroduce a fixed sleep after it. A pane
  created with `new-session` is awaited with `wait_for_pane_shell`, and output
  produced *inside* a pane with `wait_for_file`.
- The save script has a `main()` guard so tests can `source` it to call
  extraction functions directly without executing the full save flow.
- Tests use polling helpers (`wait_for_child`, `wait_for_descendant`,
  `wait_for_death`) instead of fixed `sleep` -- fast on fast machines,
  tolerant on slow CI.
- `kill_pane_children()` does tree-walk cleanup instead of inline kill patterns.
- The Docker image ships tmux 3.4, which rewrites `:` and `.` in session names
  to `_`. A test that asks for a session called `v1.2` there gets `v1_2` and
  passes without testing anything. The `hostile_session_names` suite in
  `test/run-tests.sh` therefore asks tmux (`new-session -P -F
  '#{session_name}'`) what name it actually created and skips-with-notice when
  it was rewritten, rather than parsing a version string. `|` is never
  rewritten, so it is the case that reproduces on every version, and
  `test/target-resolution-unit-tests.sh` covers the parsing itself on all
  platforms by driving the functions against a fabricated pane table.
- npm packages are pinned to major versions: `claude-code@^2`,
  `@github/copilot@^1`, `codex@^0`, `opencode-ai@^1`, `pi-coding-agent@^0`.

## Antigravity CLI (`agy`)

`get_agy_session()` uses `scripts/py/agy_session.py` to read only log files
opened by the candidate PID. `Streaming conversation`, stream-start and redraw
events identify the selected UUID; empty redraws clear a prior selection. Subagent
conversations are never the selection; see
[docs/assistants.md](docs/assistants.md#antigravity-cli-agy). This
is an observed logging contract. Do not replace it with newest-by-cwd lookup:
several agy instances can share the same workspace. `--conversation` in argv
is the fallback, except when the log explicitly cleared the selection. Initial
prompts, continue/new-project selectors and the old `--log-file` are not replayed.
Relative custom logs are matched to open files using the process cwd, never the
save hook's cwd. Replay strips whole log values before flattening exact Linux
argv; the macOS fallback consumes the complete flattened value so its trailing
words cannot truncate later permission flags.

`-r` and `--resume` are never value-taking options. agy's public docs show
`agy -r <id>` but not whether the value is required; `--resume` is not in the
public flag reference, and the pinned test agy (1.4.3) has neither. If `-r`
takes an optional value, the generic "next word is the value" rule would
swallow a following `--sandbox` on replay. `agy_session.py --replay` therefore
strips them itself and consumes only an adjacent UUID; they stay out of
`OPTION_VALUE_FLAGS_FALLBACK_agy`, `SESSION_FLAG_PATTERN_agy` and
`SESSION_FLAGS_FALLBACK_agy`. The argv fallback accepts them only with a UUID.
Revisit this once a `--help` line from a version that has them is known.

Three further behaviours, observed on agy 1.5.30 in PR #150 and documented nowhere:

| Assumption | Why it matters | How to check |
|-----------|---------------|--------------|
| **One stream start per subagent, and only the viewed conversation gets `Streaming conversation`** | After a `Streaming conversation X` line, `selected_session()` ignores `Starting conversation update stream for Y` (Y != X). If agy stops logging `Streaming conversation` on a switch or `/new`, a switch is missed; if it starts logging it for subagents, a subagent is selected | Start a task that spawns subagents, then `grep -E 'Streaming conversation\|Starting conversation update stream' ~/.gemini/antigravity-cli/log/cli-*.log` |
| **`conversation_summaries.db` has `conversation_summaries(conversation_id, parent_conversation_id)`** | `root_conversation()` walks a viewed or argv-supplied subagent up to its top-level parent. It stops at the last id that still has a row, so a deleted parent is never resumed. A missing db keeps the id silently; an unreadable one or a changed schema keeps it and logs `agy_session: cannot ...` to stderr | `sqlite3 ~/.gemini/antigravity-cli/conversation_summaries.db '.schema conversation_summaries'`, and `select conversation_id, parent_conversation_id from conversation_summaries where parent_conversation_id != ''` |
| **agy holds other agy processes' `cli-*.log` files open read-only** | It watches its log directory. `log_paths()` skips read-only descriptors (`/proc/<pid>/fdinfo` flags, or the `lsof -F a` access field), otherwise sibling panes' selections conflict and the pane is dropped or takes another pane's id | With two agy panes running, `lsof -n -P -a -p <pid> -F0fan` shows the other pane's log with access `r` and the own log with `w`/`u` |

`test/agy-unit-tests.sh` covers both shell/AWK detection and isolated log fixtures.
`test/agy-e2e.py` runs real agy and tmux with a private home/socket in CI, pins
actual log ownership, and verifies save/restart/restore routing. Selection
events are explicitly seeded fixtures, not an authenticated upstream contract.
`test/agy-live-lifecycle.py` is opt-in and uses a real local account/session on
its own tmux socket without sending a prompt. It requires a known existing
history string and a logged redraw, not the production resolver's argv fallback.
Do not call it authenticated coverage in CI: only a local run with an existing
conversation establishes that.

## Rovo CLI (`rovo`)

Rovo is the only assistant whose hook the user wires up by hand: the plugin
never edits `~/.rovo/config.yml` (see `docs/assistants.md#rovo-cli`). Save
resolves a pane only through the PID-keyed `rovo-<pid>.json` written by
`hooks/rovo-session-track.sh`, falling back to an explicit `--restore <uuid>`
in that process's argv; it never picks the newest session in the cwd, because
several Rovo processes can share a workspace. Every UUID, from either source,
must name a persisted session under `rovo_sessions_dir()` whose
`metadata.json` `workspace_path` equals the pane cwd. Restore types
`rovo run --restore <uuid>` and never replays `cli_args`.

The hook must never block and never exit non-zero (see the upstream table):
keep the bounded stdin read and the status-0 EXIT trap.
`test/rovo-unit-tests.sh` simulates an open stdin with a FIFO and a failing
`mv` with a stub on `PATH`. There is no real-binary Rovo test: every Rovo
row in the upstream table is an observation, not a contract test.

## Adding a new assistant

1. Add a `case` pattern in `detect_tool()` in `scripts/lib-detect.sh`
2. Add a `get_<tool>_session()` function in `scripts/save-assistant-sessions.sh`
   - If an env var relocates the tool's session store, add it to
     `state_root_var()` / `state_root_default()` in `scripts/lib-replay.sh` and
     its resolver to `pinned_state_root()`, so restore pins the same root
     (`test/save-hardening-unit-tests.sh` fails if the three disagree)
3. Add a restore command in `scripts/restore-assistant-sessions.sh`
4. Optionally add a hook/plugin in `hooks/` if the tool doesn't expose session IDs externally
5. Update install/uninstall recipes in `justfile` and `tmux-assistant-resurrect.tmux` if a new hook was added
6. Add tests in `test/run-tests.sh`
7. Document it: the supported list in `README.md` (intro, How it works,
   installation; assistants are not prerequisites), a row in the extraction table plus a section in
   `docs/assistants.md`, a row in the troubleshooting table and any limitations
   in `docs/troubleshooting.md`, and its state-root variable in
   `docs/configuration.md` if it has one

## Commit messages

Use [Conventional Commits](https://www.conventionalcommits.org/):
- `feat: add support for <tool>`
- `fix: handle <edge case>`
- `docs: document <option>`
