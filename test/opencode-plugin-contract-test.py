#!/usr/bin/env python3
"""Real OpenCode V1/V2 plugin contract; no login, prompts, or live dotfiles.

V1 is checked through its server plugin. The V2 tracker is a TUI plugin, so the
V2 half checks installation and loading here; a session shown in a TUI needs a
terminal, which test/opencode2-tui-contract-test.sh provides through tmux.

Usage: python3 test/opencode-plugin-contract-test.py /path/to/v1/opencode /path/to/v2/opencode
Install the binaries in separate temporary npm prefixes. Requires POSIX process
groups (Linux/macOS), bash, jq, and Node/Bun as required by the supplied binaries.
"""

import base64
import contextlib
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request


REPO = Path(__file__).resolve().parent.parent
ERROR = "Plugin must export a default definition with an id and an effect or setup function."


def wait_for(read, predicate, label):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        try:
            value = read()
            if predicate(value):
                return value
        except (urllib.error.URLError, OSError, ValueError):
            pass
        time.sleep(0.1)
    raise AssertionError(f"Timed out: {label}")


def holds_for(read, predicate, label, window=1.5):
    """Require predicate on every sample over the window (for "nothing changes")."""
    deadline = time.monotonic() + window
    while time.monotonic() < deadline:
        value = read()
        if not predicate(value):
            raise AssertionError(f"{label}: {value!r}")
        time.sleep(0.1)


@contextlib.contextmanager
def server(binary, home, env):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    # Only a throwaway local password; credentials never leave this process.
    headers = {
        "Authorization": "Basic "
        + base64.b64encode(b"opencode:isolated-contract-test").decode(),
        "Content-Type": "application/json",
    }

    def request(route, method="GET", body=None):
        url = f"http://127.0.0.1:{port}{route}?directory={urllib.parse.quote(str(home))}"
        req = urllib.request.Request(
            url,
            headers=headers,
            method=method,
            data=json.dumps(body).encode() if body is not None else None,
        )
        with urllib.request.urlopen(req, timeout=3) as response:
            return json.load(response)

    with (home / "server.log").open("w") as log:
        proc = subprocess.Popen(
            [str(binary), "serve", "--hostname", "127.0.0.1", "--port", str(port)],
            env=env,
            cwd=home,
            stdout=log,
            stderr=log,
            start_new_session=True,
        )
        try:
            yield request
        finally:
            # Kill only the process group created by this test, including native
            # children of npm launchers. Never contact a shared OpenCode service.
            try:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=10)
            except ProcessLookupError:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=10)


def preinstall_plugin_sdk(home, version):
    """Install the plugin SDK that V1 would otherwise fetch on its first start.

    With any file in its plugins directory, V1 npm-installs @opencode-ai/plugin
    into its config directory before it serves a request. On a fresh home that
    in-process install now stalls for a minute or more, or never finishes (also
    with a one-line plugin, so not because of the tracker), and "V1 ready" timed
    out on macOS CI from early December 2026 with pinned binaries. Installing the same pinned version beforehand,
    with plain npm, keeps network bootstrap out of the timed contract while V1
    still loads the tracker from its own plugins directory.
    """
    config = home / ".config/opencode"
    config.mkdir(parents=True, exist_ok=True)
    # Ignore npm settings inherited from the caller (npm_config_global would
    # install somewhere else and still succeed).
    env = {k: v for k, v in os.environ.items() if not k.lower().startswith("npm_config_")}
    result = subprocess.run(
        ["npm", "install", "--prefix", str(config), "--no-audit", "--no-fund", "--ignore-scripts",
         f"@opencode-ai/plugin@{version.split()[-1].lstrip('v')}"],
        env=env,
        capture_output=True,
        text=True,
        timeout=180,
    )
    if result.returncode != 0:
        raise AssertionError(f"Plugin SDK preinstall failed:\n{result.stdout}{result.stderr}")
    assert (config / "node_modules/@opencode-ai/plugin/package.json").is_file(), "Plugin SDK was not installed"


def install(env):
    subprocess.run(
        ["bash", str(REPO / "tmux-assistant-resurrect.tmux")],
        env=env,
        check=True,
        capture_output=True,
        timeout=60,
    )


def run(v1, v2, root):
    fake = root / "bin"
    fake.mkdir()
    tmux = fake / "tmux"
    tmux.write_text(
        '#!/bin/sh\ncase "$*" in\n'
        '  *show-option*assistant-resurrect-capture-env) printf TEST_CAPTURE_VAR ;;\n'
        "esac\nexit 0\n"
    )
    tmux.chmod(0o755)

    def environment(home, binary):
        home.mkdir()
        return {
            "HOME": str(home),
            "PATH": f"{fake}:{binary.parent}:{os.environ['PATH']}",
            "XDG_CONFIG_HOME": str(home / ".config"),
            "XDG_DATA_HOME": str(home / ".local/share"),
            "XDG_STATE_HOME": str(home / ".local/state"),
            "XDG_CACHE_HOME": str(home / ".cache"),
            "TMPDIR": str(root),
            "TMUX_ASSISTANT_RESURRECT_DIR": str(home / "assistant-state"),
            "TMUX_PANE": "%contract-test",
            "TEST_CAPTURE_VAR": "contract value",
            "OPENCODE_SERVER_PASSWORD": "isolated-contract-test",
        }

    home = root / "v1"
    env = environment(home, v1)
    version = subprocess.check_output([str(v1), "--version"], env=env, text=True, timeout=20).strip()
    assert version.startswith(("1.", "v1.", "opencode v1.")), version
    v1_version = version
    preinstall_plugin_sdk(home, v1_version)
    install(env)
    plugin = home / ".config/opencode/plugins/session-tracker.js"
    assert plugin.is_symlink(), "V1 tracker was not installed"
    state = Path(env["TMUX_ASSISTANT_RESURRECT_DIR"])

    def read_state():
        files = list(state.glob("opencode-*.json"))
        return json.loads(files[0].read_text()) if len(files) == 1 else None

    with server(v1, home, env) as request:
        wait_for(lambda: request("/session"), lambda value: isinstance(value, list), "V1 ready")
        # Real session.created events from upstream, including two sessions in
        # one directory. No fabricated state artifact and no model/API call.
        for title in ("contract first", "contract second"):
            info = request("/session", "POST", {"title": title})
            data = wait_for(
                read_state,
                lambda value: value is not None and value["session_id"] == info["id"],
                "V1 native session.created tracking",
            )
            assert data["session"]["id"] == info["id"]
            assert data["env"]["TEST_CAPTURE_VAR"] == "contract value"
            assert data["env"]["tmux_pane"] == "%contract-test"
            assert (state / f"opencode-{data['pid']}.json").stat().st_mode & 0o777 == 0o600
        second = info
        first = next(s for s in request("/session") if s["title"] == "contract first")
        request(f"/session/{second['id']}", "PATCH", {"title": "contract updated"})
        wait_for(
            read_state,
            lambda value: value is not None and value["session"].get("title") == "contract updated",
            "V1 native session.updated tracking",
        )

        # The file must name the session in use, not the last one any event
        # mentioned. noReply records a user message without a model call.
        def prompt(session_id):
            request(
                f"/session/{session_id}/message",
                "POST",
                {"noReply": True, "parts": [{"type": "text", "text": "contract"}]},
            )

        def stays(session_id, label):
            # A wrong write lands asynchronously, so one sample proves little:
            # every sample over the window must name the expected session.
            holds_for(read_state, lambda value: value is not None and value["session_id"] == session_id, label)

        prompt(first["id"])
        wait_for(read_state, lambda value: value and value["session_id"] == first["id"], "V1 user message records its session")
        request(f"/session/{second['id']}", "PATCH", {"title": "renamed elsewhere"})
        stays(first["id"], "V1 rename of another session leaves the recorded one")
        child = request("/session", "POST", {"title": "contract child", "parentID": first["id"]})
        prompt(child["id"])
        stays(first["id"], "V1 subagent session is never recorded")
        request("/tui/select-session", "POST", {"sessionID": second["id"]})
        wait_for(read_state, lambda value: value and value["session_id"] == second["id"], "V1 tui.session.select records its session")
    wait_for(lambda: list(state.glob("*.json")), lambda files: not files, "V1 exit cleanup")

    # A session from before the process started (a restored pane) is recorded
    # with its metadata, fetched from the server, once it is used.
    with server(v1, home, env) as request:
        wait_for(lambda: request("/session"), lambda value: isinstance(value, list), "V1 restart ready")
        holds_for(read_state, lambda value: value is None, "V1 restart recorded a session before it was used")
        request(
            f"/session/{first['id']}/message",
            "POST",
            {"noReply": True, "parts": [{"type": "text", "text": "contract"}]},
        )
        data = wait_for(read_state, lambda value: value and value["session_id"] == first["id"], "V1 pre-existing session recorded")
        assert data["session"].get("title") == "contract first", data["session"]
    wait_for(lambda: list(state.glob("*.json")), lambda files: not files, "V1 restart exit cleanup")
    print(
        f"PASS: {version} native plugin loads, records the session in use (not renamed or "
        "subagent sessions), follows tui.session.select, captures env, cleans up"
    )

    home = root / "v2"
    env = environment(home, v2)
    version = subprocess.check_output([str(v2), "--version"], env=env, text=True, timeout=20).strip()
    assert version.startswith(("2.", "v2.", "opencode v2.")), version
    plugin = home / ".config/opencode/plugins/session-tracker.js"
    plugin.parent.mkdir(parents=True)
    plugin.symlink_to(REPO / "hooks/opencode-session-track.js")
    with server(v2, home, env) as request:
        inventory = wait_for(
            lambda: request("/api/plugin")["data"],
            lambda items: any(item.get("state", {}).get("error") == ERROR for item in items),
            "V2 rejects V1 plugin with the reported error",
        )
        assert any(item.get("source", {}).get("path", "").endswith("session-tracker.js") for item in inventory)
    print(f"PASS: {version} reproduces issue #107 with the native V1 plugin")

    install(env)
    install(env)
    assert not plugin.is_symlink() and not plugin.exists(), "V2 must not reinstall the V1 tracker"
    tracker2 = home / ".config/opencode/plugins/assistant-resurrect"
    assert tracker2.is_symlink(), "V2 tracker was not installed"
    assert tracker2.resolve() == (REPO / "hooks/opencode2").resolve()
    assert "claude-session-track" in (home / ".claude/settings.json").read_text()
    with server(v2, home, env) as request:
        inventory = wait_for(
            lambda: request("/api/plugin")["data"], lambda items: bool(items), "V2 inventory ready"
        )
        # The tracker has only a TUI part, so the server has nothing of it to
        # load or list. What it must not do is report it, or the V1 file, as failed.
        assert not any(item.get("state", {}).get("status") == "failed" for item in inventory)
        assert not any(item.get("source", {}).get("path", "").endswith("session-tracker.js") for item in inventory)
    print(f"PASS: {version} starts with the V2 tracker installed and no failed plugin after repeated installs; Claude remains installed")

    # V2 also provides opencode2, while V1 can win the opencode name on PATH.
    # Both use the same global config; probing only opencode misses this case.
    assert (v2.parent / "opencode2").exists(), "Expected the official V2 alternate executable"
    env["PATH"] = f"{fake}:{v1.parent}:{v2.parent}:{os.environ['PATH']}"
    plugin.symlink_to(REPO / "hooks/opencode-session-track.js")
    install(env)
    assert not plugin.is_symlink() and not plugin.exists(), "Mixed V1/V2 must not install a shared V1 tracker"
    assert tracker2.is_symlink(), "Mixed V1/V2 must keep the V2 tracker"
    print("PASS: mixed V1 opencode / V2 opencode2 installation removes the V1 tracker and keeps the V2 one")

    # V1 scans the plugin directory for files only. The V2 tracker is a
    # directory, so a V1 server that finds it in its config must start without
    # it. A fresh home: V2 has migrated the database in the one above.
    home = root / "v1-beside-v2"
    env = environment(home, v1)
    preinstall_plugin_sdk(home, v1_version)
    tracker2 = home / ".config/opencode/plugins/assistant-resurrect"
    tracker2.parent.mkdir(parents=True)
    tracker2.symlink_to(REPO / "hooks/opencode2")
    with server(v1, home, env) as request:
        wait_for(lambda: request("/session"), lambda value: isinstance(value, list), "V1 ready beside the V2 tracker")
        info = request("/session", "POST", {"title": "contract mixed"})
        assert info["id"], "V1 could not create a session beside the V2 tracker"
        # Checked while the server runs: a tracker that did load removes its
        # own file on shutdown. It polls once a second, so give it two polls.
        time.sleep(2.5)
        assert not list(Path(env["TMUX_ASSISTANT_RESURRECT_DIR"]).glob("opencode-*.json")), "V1 loaded a tracker it should not see"
    print("PASS: V1 starts and creates a session with the V2 tracker directory present, and loads no tracker")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    # Keep the .bin directory in PATH for the installer's version probe. Do not
    # resolve the symlink to the npm package's differently named launcher.
    binaries = [Path(arg).absolute() for arg in sys.argv[1:]]
    with tempfile.TemporaryDirectory(prefix="opencode-plugin-contract-") as temp:
        run(*binaries, Path(temp).resolve())
