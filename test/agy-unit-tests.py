#!/usr/bin/env python3
"""Hermetic tests for the observed agy PID-log contract; no account required."""

import importlib.util
import os
import shutil
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location(
    "agy_session", ROOT / "scripts/py/agy_session.py"
)
agy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(agy)
A = "819ede29-d40e-41d8-8e91-e7cd0f8f7ea8"
B = "e8d5d5bb-d278-44cc-9ba3-79b6896dce97"
C = "5cf2de7b-2ab1-4d73-b50b-6881eae9c8ed"


def isolate_home(case):
    """Never fall back to the runner's real ~/.gemini summary db."""
    home = tempfile.TemporaryDirectory()
    case.addCleanup(home.cleanup)
    patcher = patch.object(agy.Path, "home", return_value=Path(home.name))
    patcher.start()
    case.addCleanup(patcher.stop)


class Sessions(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        isolate_home(self)
        self.path = Path(self.temp.name) / "cli-test.log"

    def write(self, text):
        self.path.write_text(text)
        return self.path

    def resolve(self, text, args="agy"):
        self.write(text)
        with patch.object(agy, "log_paths", return_value=[self.path]):
            return agy.resolve(123, args)

    def test_stream_selection(self):
        self.assertEqual(self.resolve(f"I manager.go] Streaming conversation {A}\n"), A)

    def test_switch_overrides_launch_id(self):
        self.assertEqual(
            self.resolve(
                f"Streaming conversation {A}\nStarting conversation update stream for {A}\n"
                f"Streaming conversation {B}\nStarting conversation update stream for {B}\n",
                f"agy --conversation {A}",
            ),
            B,
        )

    def test_subagent_stream_does_not_replace_top_level(self):
        self.assertEqual(
            self.resolve(
                f"Streaming conversation {A}\nStarting conversation update stream for {A}\n"
                f"Starting conversation update stream for {B}\n"
                f"Starting conversation update stream for {C}\n"
            ),
            A,
        )

    def test_new_conversation_in_running_process_keeps_subagents_out(self):
        # /new inside a running TUI: the old view is cleared, the new top-level
        # conversation is streamed, then its subagents start their own streams.
        self.assertEqual(
            self.resolve(
                f"Streaming conversation {A}\nStarting conversation update stream for {A}\n"
                "Full redraw completed (RerenderAll) for conversation  (epoch 3, items 1)\n"
                f"Streaming conversation {C}\nStarting conversation update stream for {C}\n"
                f"Starting conversation update stream for {B}\n"
                f"Starting conversation update stream for {A}\n",
                f"agy --conversation {A}",
            ),
            C,
        )

    def test_stream_start_alone_still_selects(self):
        self.assertEqual(
            self.resolve(f"Starting conversation update stream for {A}\n"), A
        )

    def summaries(self, rows):
        home = Path(self.temp.name) / "antigravity-cli"
        (home / "log").mkdir(parents=True)
        self.path = home / "log" / "cli-test.log"
        db = sqlite3.connect(home / "conversation_summaries.db")
        db.execute(
            "create table conversation_summaries"
            " (conversation_id text primary key, parent_conversation_id text)"
        )
        db.executemany("insert into conversation_summaries values (?, ?)", rows)
        db.commit()
        db.close()

    def test_viewed_subagent_resolves_to_parent(self):
        self.summaries([(A, ""), (B, A)])
        self.assertEqual(
            self.resolve(
                f"Streaming conversation {A}\n"
                f"Full redraw completed (RerenderAll) for conversation {B} (epoch 1, items 2)\n"
            ),
            A,
        )

    def test_nested_subagent_argv_resolves_to_root(self):
        self.summaries([(A, ""), (B, A), (C, B)])
        self.assertEqual(self.resolve("", f"agy --conversation {C}"), A)

    def test_deleted_parent_keeps_last_existing_id(self):
        # B's parent A has no row of its own (deleted): `agy --conversation A`
        # would fail on restore, so B, the last id that exists, is kept.
        self.summaries([(B, A), (C, B)])
        self.assertEqual(self.resolve(f"Streaming conversation {C}\n"), B)
        self.assertEqual(self.resolve("", f"agy --conversation {B}"), B)

    def test_unreadable_summary_db_is_reported(self):
        home = Path(self.temp.name) / "antigravity-cli"
        (home / "log").mkdir(parents=True)
        self.path = home / "log" / "cli-test.log"
        (home / "conversation_summaries.db").write_text("not a database")
        with patch.object(agy.sys, "stderr", new_callable=__import__("io").StringIO) as err:
            self.assertEqual(self.resolve(f"Streaming conversation {B}\n"), B)
        self.assertIn("conversation_summaries.db", err.getvalue())

    def test_inaccessible_summary_db_keeps_selection(self):
        self.summaries([(A, ""), (B, A)])
        with (
            patch.object(agy.Path, "is_file", side_effect=PermissionError("denied")),
            patch.object(agy.sys, "stderr", new_callable=__import__("io").StringIO) as err,
        ):
            self.assertEqual(agy.root_conversation(B, agy.summary_dbs([self.path])), B)
        self.assertIn("denied", err.getvalue())

    def test_parent_cycle_keeps_selection(self):
        self.summaries([(B, C), (C, B)])
        self.assertEqual(self.resolve(f"Streaming conversation {B}\n"), B)

    def test_unknown_conversation_keeps_selection(self):
        self.summaries([(A, "")])
        self.assertEqual(self.resolve(f"Streaming conversation {B}\n"), B)

    def test_picker_preview_does_not_switch(self):
        self.assertEqual(
            self.resolve(
                f"Streaming conversation {A}\nGetConversationDetail: found conversation {B} (active=false)\n"
            ),
            A,
        )

    def test_clear_does_not_restore_old_argv(self):
        self.assertEqual(
            self.resolve(
                f"Streaming conversation {A}\nFull redraw completed (RerenderAll) for conversation  (epoch 0, items 1)\n",
                f"agy --conversation {A}",
            ),
            "",
        )

    def test_redraw_of_current_conversation(self):
        self.assertEqual(
            self.resolve(
                f"Full redraw completed (RerenderAll) for conversation {B} (epoch 0, items 10)\n"
            ),
            B,
        )

    def test_argv_fallback(self):
        with patch.object(agy, "log_paths", return_value=[]):
            for args in [
                f"agy --conversation {A}",
                f"agy --conversation={A}",
                f"agy --resume {A}",
                f"agy --resume={A}",
                f"agy -r {A}",
            ]:
                self.assertEqual(agy.resolve(123, args), A)
            self.assertEqual(agy.resolve(123, "agy --continue"), "")
            self.assertEqual(agy.resolve(123, "agy --conversation not-a-uuid"), "")

    def test_conflicting_logs_fail_closed(self):
        other = Path(self.temp.name) / "other.log"
        self.write(f"Streaming conversation {A}\n")
        other.write_text(f"Streaming conversation {B}\n")
        with patch.object(agy, "log_paths", return_value=[self.path, other]):
            self.assertEqual(agy.resolve(123, f"agy --conversation {A}"), "")

    def test_noninteractive_is_not_restored(self):
        self.assertEqual(
            self.resolve(
                f"Streaming conversation {A}\n", f"agy --conversation {A} --print hello"
            ),
            "",
        )

    def test_prompt_words_do_not_select_noninteractive_mode(self):
        for prompt in [
            "--prompt-interactive fix the -p handling",
            "-i explain --print",
        ]:
            self.assertEqual(
                self.resolve(f"Streaming conversation {A}\n", "agy " + prompt), A
            )

    def test_prompt_cannot_supply_a_session_selector(self):
        with patch.object(agy, "log_paths", return_value=[]):
            self.assertEqual(
                agy.resolve(
                    123, f"agy --prompt-interactive please use --conversation {A}"
                ),
                "",
            )

    def test_missing_log(self):
        self.assertEqual(agy.selected_session(self.path), (False, ""))

    def test_pid_specific_files_same_workspace(self):
        other = Path(self.temp.name) / "other.log"
        self.write(f"Streaming conversation {A}\n")
        other.write_text(f"Streaming conversation {B}\n")
        with patch.object(
            agy,
            "log_paths",
            side_effect=lambda pid, args, cwd: [self.path if pid == 101 else other],
        ):
            self.assertEqual(agy.resolve(101, "agy"), A)
            self.assertEqual(agy.resolve(102, "agy"), B)

    def test_lsof_custom_log_with_spaces(self):
        # lsof is a POSIX contract; keep fixture paths POSIX even on the
        # Windows portability canary, which never runs a real lsof process.
        path = "/tmp/Antigravity Work/my custom.log"
        result = type(
            "Result", (), {"stdout": b"p123\0\nf4\0n" + path.encode() + b"\0\n"}
        )()
        with (
            patch.object(agy.Path, "is_dir", return_value=False),
            patch.object(agy.Path, "is_file", return_value=True),
            # Windows pathlib does not consider /tmp/... an absolute path.
            patch.object(agy.Path, "is_absolute", return_value=False),
            patch.object(agy.subprocess, "run", return_value=result),
            patch.object(agy, "exact_argv", return_value=None),
        ):
            self.assertEqual(agy.log_paths(123, "agy --log-file=" + path), [path])
            native = "/tmp/antigravity-cli/log/cli-test.log"
            result.stdout = b"p123\0\nf4\0n" + native.encode() + b"\0\n"
            self.assertEqual(agy.log_paths(123, "agy"), [native])

    def test_lsof_skips_readonly_watched_sibling_logs(self):
        own = "/tmp/antigravity-cli/log/cli-own.log"
        sibling = "/tmp/antigravity-cli/log/cli-sibling.log"
        result = type(
            "Result",
            (),
            {
                "stdout": (
                    b"p123\0\n"
                    b"f1\0aw\0n" + own.encode() + b"\0\n"
                    b"f2\0aw\0n" + own.encode() + b"\0\n"
                    b"f12\0ar\0n" + sibling.encode() + b"\0\n"
                    b"f26\0ar\0n" + own.encode() + b"\0\n"
                )
            },
        )()
        with (
            patch.object(agy.Path, "is_dir", return_value=False),
            patch.object(agy.Path, "is_file", return_value=True),
            patch.object(agy.subprocess, "run", return_value=result),
            patch.object(agy, "exact_argv", return_value=None),
        ):
            self.assertEqual(agy.log_paths(123, "agy"), [own])

    def test_proc_fd_is_readonly(self):
        proc_pid = Path(self.temp.name) / "proc123"
        fdinfo = proc_pid / "fdinfo"
        fdinfo.mkdir(parents=True)
        (fdinfo / "1").write_text("pos:\t0\nflags:\t0100001\n")
        (fdinfo / "2").write_text("pos:\t0\nflags:\t0100002\n")
        (fdinfo / "12").write_text("pos:\t0\nflags:\t0100000\n")
        self.assertFalse(agy._proc_fd_is_readonly(proc_pid, "1"))
        self.assertFalse(agy._proc_fd_is_readonly(proc_pid, "2"))
        self.assertTrue(agy._proc_fd_is_readonly(proc_pid, "12"))
        self.assertFalse(agy._proc_fd_is_readonly(proc_pid, "99"))

    def test_lsof_skips_network_name_lookups(self):
        # Host and port lookups for a process's sockets can stall on slow
        # reverse DNS past the timeout; log discovery needs file paths only.
        result = type("Result", (), {"stdout": b""})()
        with (
            patch.object(agy.Path, "is_dir", return_value=False),
            patch.object(agy.subprocess, "run", return_value=result) as run,
            patch.object(agy, "exact_argv", return_value=None),
        ):
            agy.log_paths(123, "agy")
        argv = run.call_args.args[0]
        self.assertEqual(argv[0], "lsof")
        self.assertIn("-n", argv)
        self.assertIn("-P", argv)

    def test_invalid_pid(self):
        for pid in [0, 1, -2, "not-a-pid"]:
            self.assertEqual(agy.log_paths(pid, "agy"), [])

    @unittest.skipUnless(
        Path("/proc/self/fd").is_dir() or shutil.which("lsof"), "needs /proc or lsof"
    )
    def test_real_open_relative_log_switch_and_clear(self):
        # Exercise the OS producer, not a fabricated log_paths result.
        self.write(f"Streaming conversation {B}\n")
        old_cwd = Path.cwd()
        self.addCleanup(os.chdir, old_cwd)
        os.chdir(self.temp.name)
        with self.path.open("a") as log:
            for spelling in [
                "cli-test.log",
                "./cli-test.log",
                str(self.path.resolve()),
            ]:
                args = f"agy --log-file {spelling} --conversation {A}"
                self.assertEqual(agy.resolve(os.getpid(), args), B)
            self.assertEqual(
                agy.resolve(
                    os.getpid(),
                    f"agy --log-file missing.log --log-file cli-test.log --conversation {A}",
                ),
                B,
            )
            log.write(
                "Full redraw completed (RerenderAll) for conversation  (epoch 0, items 1)\n"
            )
            log.flush()
            self.assertEqual(
                agy.resolve(
                    os.getpid(), f"agy --log-file cli-test.log --conversation {A}"
                ),
                "",
            )

    @unittest.skipUnless(os.name == "posix", "lsof uses POSIX paths")
    def test_lsof_cwd_normalizes_relative_log(self):
        path = self.write(f"Streaming conversation {B}\n").resolve()
        result = type(
            "Result",
            (),
            {
                "stdout": (
                    b"p123\0\nfcwd\0n"
                    + os.fsencode(path.parent)
                    + b"\0\nf4\0n"
                    + os.fsencode(path)
                    + b"\0\n"
                )
            },
        )()
        with (
            patch.object(agy.Path, "is_dir", return_value=False),
            patch.object(agy.subprocess, "run", return_value=result),
            patch.object(agy, "exact_argv", return_value=None),
        ):
            self.assertEqual(
                agy.resolve(123, f"agy --log-file ./cli-test.log --conversation {A}"), B
            )


class Replay(unittest.TestCase):
    value_flags = {
        "--log-file",
        "--conversation",
        "--model",
        "--effort",
        "--add-dir",
        "--mode",
    }

    def test_resume_aliases_are_stripped(self):
        with patch.object(agy, "exact_argv", return_value=None):
            for args in [
                f"agy --dangerously-skip-permissions --resume {A}",
                f"agy --dangerously-skip-permissions --resume={A}",
                f"agy --dangerously-skip-permissions -r {A}",
            ]:
                self.assertEqual(
                    agy.replay_args(123, args, self.value_flags),
                    "--dangerously-skip-permissions",
                )

    def test_resume_aliases_never_swallow_a_flag(self):
        # Whether agy's -r takes an optional value is unverified, so the
        # following flag must survive, both flattened and from exact argv.
        for args in [
            "agy -r --sandbox --model test",
            "agy --resume --sandbox --model test",
            f"agy -r {A} --sandbox --model test",
        ]:
            with patch.object(agy, "exact_argv", return_value=None):
                self.assertEqual(
                    agy.replay_args(123, args, self.value_flags),
                    "--sandbox --model test",
                )
            with patch.object(agy, "exact_argv", return_value=args.split()[1:]):
                self.assertEqual(
                    agy.replay_args(123, "ignored", self.value_flags),
                    "--sandbox --model test",
                )

    def test_resume_flag_without_uuid_is_not_a_selector(self):
        with patch.object(agy, "log_paths", return_value=[]):
            self.assertEqual(agy.resolve(123, "agy -r --sandbox"), "")

    def test_flattened_log_path_preserves_restrictions(self):
        for option in ["--log-file ", "--log-file="]:
            with patch.object(agy, "exact_argv", return_value=None):
                self.assertEqual(
                    agy.replay_args(
                        123,
                        "agy --dangerously-skip-permissions "
                        + option
                        + "/tmp/My Project/old.log --sandbox --model test",
                        self.value_flags,
                    ),
                    "--dangerously-skip-permissions --sandbox --model test",
                )

    def test_exact_values_never_become_options(self):
        words = [
            "--log-file",
            "/tmp/My --sandbox/log\n--dangerously-skip-permissions",
            "--add-dir",
            "/tmp/My Project",
            "--sandbox",
            "--mode",
            "plan",
            "--prompt-interactive",
            "explain -p\n--dangerously-skip-permissions",
        ]
        with patch.object(agy, "exact_argv", return_value=words):
            self.assertEqual(
                agy.replay_args(123, "ignored", self.value_flags),
                "--sandbox --mode plan",
            )

    def test_flattened_multiline_prompt_stays_out(self):
        with patch.object(agy, "exact_argv", return_value=None):
            self.assertEqual(
                agy.replay_args(
                    123,
                    "agy --sandbox -i explain\n--dangerously-skip-permissions",
                    self.value_flags,
                ),
                "--sandbox",
            )

    def test_exact_flag_shaped_value_is_not_a_permission(self):
        with patch.object(
            agy,
            "exact_argv",
            return_value=["--log-file", "--dangerously-skip-permissions", "--sandbox"],
        ):
            self.assertEqual(
                agy.replay_args(123, "ignored", self.value_flags), "--sandbox"
            )


class LifecycleOracle(unittest.TestCase):
    def test_argv_or_login_screen_cannot_prove_loaded_history(self):
        spec = importlib.util.spec_from_file_location(
            "lifecycle", ROOT / "test/agy-live-lifecycle.py"
        )
        lifecycle = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(lifecycle)
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / "cli.log"
            log.write_text(f"Streaming conversation {A}\n")
            marker = "a distinctive old answer"
            self.assertFalse(lifecycle.observed_history([log], A, "Sign in", marker))
            self.assertFalse(lifecycle.observed_history([], A, marker, marker))
            log.write_text(
                f"Full redraw completed (RerenderAll) for conversation {A} (epoch 0, items 10)\n"
            )
            self.assertTrue(lifecycle.observed_history([log], A, marker, marker))
            self.assertFalse(lifecycle.observed_history([log], B, marker, marker))
            self.assertFalse(lifecycle.observed_history([log], A, "Sign in", marker))


if __name__ == "__main__":
    unittest.main()
