#!/usr/bin/env python3
"""Real-shell regression tests using synthetic files and a disposable CLI stub.

Run directly with Python 3. Set BPH_TEST_FISH to an isolated fish binary when it
is not installed. Missing shells are explicit skips. No user startup file or
history file is read, and no Backplane service/database/network is contacted.
"""

import json
import os
import errno
import fcntl
from pathlib import Path
import pty
import select
import shutil
import subprocess
import tempfile
import termios
import time
import unittest


SCRIPTS = Path(__file__).resolve().parents[4] / "priv" / "shell_history"
CLI_STUB = r'''#!/usr/bin/env python3
import json, os, pathlib, sys, uuid
if os.environ.get("BACKPLANE_TEST_FAIL"):
    raise SystemExit(71)
body = sys.stdin.buffer.read()
if sys.argv[1:] == ["record"]:
    values = body.split(b"\0")
    if values[-1] == b"":
        values.pop()
    if len(values) != 8:
        raise SystemExit(72)
    keys = ["shell", "session", "seq", "command", "cwd", "occurred_at", "exit_code", "duration_ms"]
    event = dict(zip(keys, [value.decode("utf-8") for value in values]))
    event["argv"] = sys.argv[1:]
    path = pathlib.Path(os.environ["BACKPLANE_TEST_RECORDS"]) / (uuid.uuid4().hex + ".json")
    with path.open("x") as stream:
        json.dump(event, stream)
elif sys.argv[1:] == ["pick"]:
    sys.stdout.write(os.environ.get("BACKPLANE_TEST_SELECTION", ""))
else:
    raise SystemExit(73)
'''


def quoted(value):
    return "'" + str(value).replace("'", "'\\''") + "'"


def interactive_terminal(args, script, env, directory):
    # Fish emits editor lifecycle events only with a real terminal. All shells
    # need one to exercise their actual edit-buffer widgets and key bindings.
    master, slave = pty.openpty()
    attrs = termios.tcgetattr(slave)
    attrs[3] &= ~termios.ECHO
    termios.tcsetattr(slave, termios.TCSANOW, attrs)

    def terminal_session():
        os.setsid()
        fcntl.ioctl(0, termios.TIOCSCTTY, 0)

    child = subprocess.Popen(args, stdin=slave, stdout=slave, stderr=slave,
                             env=env, cwd=directory, preexec_fn=terminal_session)
    os.close(slave)
    output = bytearray()
    try:
        # Enter is carriage return in the terminal protocol. Fish deliberately
        # does not treat an injected Ctrl-J as an accept-line binding.
        os.write(master, (script + "\nexit\n").replace("\n", "\r").encode())
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            ready, _, _ = select.select([master], [], [], 0.05)
            if ready:
                try:
                    block = os.read(master, 65536)
                    if not block:
                        break
                    output.extend(block)
                except OSError as error:
                    if error.errno == errno.EIO:
                        break
                    raise
            if child.poll() is not None and not ready:
                break
        else:
            child.kill()
            raise TimeoutError("synthetic shell terminal did not finish: " +
                               repr(bytes(output[-1000:])))
        child.wait(timeout=2)
    finally:
        os.close(master)
        if child.poll() is None:
            child.kill()
            child.wait()
    return subprocess.CompletedProcess(args, child.returncode, output.decode(errors="replace"), "")


class HooksTest(unittest.TestCase):
    shells = {
        "bash": shutil.which("bash"),
        "zsh": shutil.which("zsh"),
        "fish": os.environ.get("BPH_TEST_FISH") or shutil.which("fish"),
    }

    def run_shell(self, shell, body, *, interactive=True, extra_env=None, prelude="", terminal=False):
        binary = self.shells[shell]
        if not binary:
            self.skipTest(f"{shell} is not installed")

        with tempfile.TemporaryDirectory(prefix="backplane-shell-test-") as directory:
            root = Path(directory)
            records = root / "records"
            records.mkdir()
            cli = root / "backplane-history"
            cli.write_text(CLI_STUB)
            cli.chmod(0o700)
            env = {
                "PATH": os.environ["PATH"],
                "HOME": str(root),
                "TERM": "dumb",
                "LANG": "C.UTF-8",
                "HISTFILE": str(root / "native-history"),
                "INPUTRC": "/dev/null",
                "ZDOTDIR": str(root / "zsh"),
                "XDG_CONFIG_HOME": str(root / "config"),
                "XDG_DATA_HOME": str(root / "data"),
                "XDG_CACHE_HOME": str(root / "cache"),
                "fish_history": "backplane_test",
                "BACKPLANE_HISTORY_CLI": str(cli),
                "BACKPLANE_TEST_RECORDS": str(records),
                "PS1": "",
                "PS2": "",
            }
            env.update(extra_env or {})
            args = {
                "bash": [binary, "--noprofile", "--norc"],
                "zsh": [binary, "-df"],
                "fish": [binary, "--no-config"],
            }[shell]
            if interactive:
                args.append("-i")
                if shell == "fish":
                    # --no-config also omits distro key-binding setup. Install
                    # only synthetic test bindings, never source user config.
                    # Fish's --no-config also implies private mode. Positive
                    # tests explicitly leave that mode in this disposable shell
                    # with a synthetic history namespace and XDG data directory.
                    private = "" if env.get("BPH_TEST_NATIVE_PRIVATE") else "set -e fish_private_mode; "
                    args += ["-C", private + "bind '' self-insert; bind \\r execute; bind \\n execute; "
                             "function fish_prompt; printf 'BPH> '; end"]
            setup = {
                "bash": "HISTCONTROL=ignorespace\nHISTSIZE=1000\n",
                "zsh": "HISTSIZE=1000\nSAVEHIST=0\nPS1=''\n",
                "fish": "",
            }[shell]
            source = f"source {quoted(SCRIPTS / ('backplane.' + shell))}\n"
            script = setup + prelude + source + body
            if interactive and (shell == "fish" or terminal):
                result = interactive_terminal(args, script, env, root)
            else:
                result = subprocess.run(args, input=script, text=True, capture_output=True,
                                        env=env, cwd=root, timeout=10)
            # Sender is detached, so the prompt never waits for this test stub.
            previous, stable = -1, 0
            for _ in range(50):
                files = list(records.glob("*.json"))
                stable = stable + 1 if len(files) == previous else 0
                if stable >= 15:
                    break
                previous = len(files)
                time.sleep(0.02)
            events = [json.loads(path.read_text()) for path in records.glob("*.json")]
            result.selection_executed = (root / "selected-command-ran").exists()
            return result, events

    def assert_capture(self, shell):
        prelude = {
            "bash": "old_prompt() { local r=$?; printf 'OLD:%s\\n' \"$r\"; return \"$r\"; }\nPROMPT_COMMAND=(old_prompt)\nPS0='OLD_PS0'\n",
            "zsh": "old_prompt() { local r=$?; print \"OLD:$r\"; return $r; }\nprecmd_functions=(old_prompt)\n",
            "fish": "function old_post --on-event fish_postexec\n printf 'OLD:%s\\n' $status\nend\n",
        }[shell]
        status_line = "printf 'SAVED:%s\\n' $status\n" if shell == "fish" else "printf 'SAVED:%s\\n' \"$?\"\n"
        body = (f"source {quoted(SCRIPTS / ('backplane.' + shell))}\n"
                "printf same >/dev/null\nprintf same >/dev/null\nfalse\n" + status_line +
                "printf '%s\\n' 'line one\nline two' >/dev/null\n")
        result, events = self.run_shell(shell, body, prelude=prelude)
        self.assertIn("SAVED:1", result.stdout, result.stderr)
        self.assertIn("OLD:1", result.stdout, result.stderr)
        repeated = [event for event in events if event["command"] == "printf same >/dev/null"]
        self.assertEqual(len(repeated), 4, (result.stderr, events))
        self.assertEqual(len({event["seq"] for event in repeated}), 2)
        self.assertEqual(len({event["session"] for event in repeated}), 1)
        for seq in {event["seq"] for event in repeated}:
            pair = [event for event in repeated if event["seq"] == seq]
            self.assertEqual({event["exit_code"] for event in pair}, {"", "0"})
            for key in ["shell", "session", "seq", "command", "cwd", "occurred_at"]:
                self.assertEqual(pair[0][key], pair[1][key])
        failures = [event for event in events if event["command"] == "false"]
        self.assertEqual({event["exit_code"] for event in failures}, {"", "1"})
        self.assertTrue(any("line one\nline two" in event["command"] for event in events))
        for event in events:
            self.assertEqual(event["argv"], ["record"])
            self.assertRegex(event["session"], r"^[A-Za-z0-9_.-]{1,96}$")
            self.assertGreater(int(event["seq"]), 0)
        if shell == "bash":
            self.assertIn("OLD_PS0", result.stderr)

    def test_bash_capture_and_existing_hooks(self):
        self.assert_capture("bash")

    def test_zsh_capture_and_existing_hooks(self):
        self.assert_capture("zsh")

    def test_fish_capture_and_existing_hooks(self):
        self.assert_capture("fish")

    def assert_privacy(self, shell):
        enable = "set -gx BACKPLANE_HISTORY_PRIVATE 1\n" if shell == "fish" else "BACKPLANE_HISTORY_PRIVATE=1\n"
        disable = "set -e BACKPLANE_HISTORY_PRIVATE\n" if shell == "fish" else "unset BACKPLANE_HISTORY_PRIVATE\n"
        body = ("printf public >/dev/null\n" + enable +
                "printf private_fixture >/dev/null\n" + disable +
                " printf leading_space_fixture >/dev/null\n" +
                "printf public_again >/dev/null\nbackplane_history_uninstall\n" +
                "printf after_uninstall_fixture >/dev/null\n")
        result, events = self.run_shell(shell, body)
        self.assertEqual(result.returncode, 0, result.stderr)
        commands = [event["command"] for event in events]
        self.assertIn("printf public >/dev/null", commands)
        self.assertIn("printf public_again >/dev/null", commands)
        self.assertFalse(any("private_fixture" in command or "leading_space_fixture" in command or
                             "after_uninstall_fixture" in command for command in commands), commands)

    def test_bash_privacy_and_uninstall(self):
        self.assert_privacy("bash")

    def test_zsh_privacy_and_uninstall(self):
        self.assert_privacy("zsh")

    def test_zsh_history_disabled_at_native_minimum(self):
        result, events = self.run_shell(
            "zsh", "HISTSIZE=0\nprintf paused_zero\nHISTSIZE=1\nprintf paused_one\n"
                   "HISTSIZE=1000\nprintf resumed\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual({event["command"] for event in events}, {"printf resumed"})

    def test_fish_privacy_and_uninstall(self):
        self.assert_privacy("fish")

    def test_no_capture_in_scripts_ci_or_private_mode(self):
        for shell in self.shells:
            if not self.shells[shell]:
                continue
            for env, interactive in [({}, False), ({"CI": "1"}, True),
                                     ({"BACKPLANE_HISTORY_PRIVATE": "1"}, True)]:
                with self.subTest(shell=shell, env=env, interactive=interactive):
                    result, events = self.run_shell(shell, "printf disabled_fixture >/dev/null\n",
                                                    interactive=interactive, extra_env=env)
                    self.assertEqual(events, [], result.stderr)

    def test_transport_failure_does_not_change_exit_status(self):
        for shell in self.shells:
            if not self.shells[shell]:
                continue
            with self.subTest(shell=shell):
                status = "$status" if shell == "fish" else '"$?"'
                result, events = self.run_shell(shell, f"false\nprintf 'SAVED:%s\\n' {status}\n",
                                                extra_env={"BACKPLANE_TEST_FAIL": "1"})
                self.assertIn("SAVED:1", result.stdout, result.stderr)
                self.assertEqual(events, [])

    def test_unfinished_execution_stays_unknown(self):
        # A normal Fish exit may run postexec. Replace the shell instead, keeping
        # the synthetic PTY alive long enough for the detached start notification.
        command = "exec sh -c 'sleep 0.2 && exit 7'"
        for shell in self.shells:
            if not self.shells[shell]:
                continue
            with self.subTest(shell=shell):
                result, events = self.run_shell(shell, command + "\n")
                self.assertEqual(result.returncode, 7)
                exiting = [event for event in events if event["command"] == command]
                self.assertEqual(len(exiting), 1, (result.stderr, events))
                self.assertEqual(exiting[0]["exit_code"], "")

    def test_separate_terminals_have_separate_sessions(self):
        _, one = self.run_shell("bash", "printf same >/dev/null\n")
        _, two = self.run_shell("bash", "printf same >/dev/null\n")
        self.assertTrue(one and two)
        self.assertNotEqual(one[0]["session"], two[0]["session"])

    def test_bash_picker_fills_buffer_without_execution(self):
        selected = "touch selected-command-ran"
        body = ("READLINE_LINE='must'; READLINE_POINT=4\nbackplane_history_search\n"
                "printf 'BUFFER:%s\\n' \"$READLINE_LINE\"\n")
        result, _ = self.run_shell("bash", body, extra_env={"BACKPLANE_TEST_SELECTION": selected})
        self.assertIn("BUFFER:" + selected, result.stdout)
        self.assertFalse(result.selection_executed)

    def test_zsh_and_fish_pickers_only_fill_editable_buffer(self):
        selected = "touch selected-command-ran"
        bodies = {
            "zsh": "bph_test_buffer() { print -r -- \"BUFFER:$BUFFER\"; BUFFER=''; }\n"
                   "zle -N bph_test_buffer\n"
                   "bindkey '^X^R' backplane_history_search\n"
                   "bindkey '^X^P' bph_test_buffer\n"
                   "fragment\x18\x12\x18\x10\n",
            "fish": "function bph_test_buffer\n"
                    "printf 'BUFFER:%s\\n' (commandline --current-buffer | string collect)\n"
                    "commandline --replace ''\nend\n"
                    "bind \\cx\\cr backplane_history_search\n"
                    "bind \\cx\\cp bph_test_buffer\n"
                    "fragment\x18\x12\x18\x10\n",
        }
        for shell, body in bodies.items():
            if not self.shells[shell]:
                continue
            with self.subTest(shell=shell):
                result, _ = self.run_shell(shell, body, terminal=True,
                                          extra_env={"BACKPLANE_TEST_SELECTION": selected})
                self.assertIn("BUFFER:" + selected, result.stdout)
                self.assertFalse(result.selection_executed)

    def test_fish_native_private_mode_and_empty_history_are_respected(self):
        for env in [{"BPH_TEST_NATIVE_PRIVATE": "1"}, {"fish_history": ""}]:
            with self.subTest(env=env):
                _, events = self.run_shell("fish", "printf native_private_fixture >/dev/null\n", extra_env=env)
                self.assertEqual(events, [])

    def test_bash_does_not_replace_debug_trap(self):
        body = "trap -p DEBUG\nbackplane_history_uninstall\ntrap -p DEBUG\n"
        result, _ = self.run_shell("bash", body, prelude="trap ':' DEBUG\n")
        self.assertEqual(result.stdout.count("trap -- ':' DEBUG"), 2)

    def test_bash_preserves_regex_match_and_pipeline_status(self):
        body = ("[[ abc =~ a(b)c ]]\nprintf 'MATCH:%s\\n' \"${BASH_REMATCH[1]}\"\n"
                "false | true\nprintf 'PIPE:%s\\n' \"${PIPESTATUS[*]}\"\n")
        result, _ = self.run_shell("bash", body)
        self.assertIn("MATCH:b", result.stdout)
        self.assertIn("PIPE:1 0", result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
