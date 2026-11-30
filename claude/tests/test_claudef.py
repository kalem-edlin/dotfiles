"""Wrapper integration tests with a fake Claude, patcher, and isolated HOME."""
import json
import os
from pathlib import Path
import pty
import subprocess
import tempfile
import time
import unittest

WRAPPER = Path(__file__).resolve().parents[1] / ".local/bin/claudef"
FAKE_CLAUDE = '''#!/usr/bin/env python3
import json, os, pathlib, sys
version = pathlib.Path(sys.argv[0]).name
if sys.argv[1:] == ["--version"]:
    print(version + " (Claude Code)")
    sys.exit(int(os.environ.get("INVALID_BINARY", "0")) if "cache" in sys.argv[0] else 0)
record = {"binary": sys.argv[0], "args": sys.argv[1:],
          "config": os.environ.get("CLAUDE_CONFIG_DIR"),
          "truecolor": os.environ.get("CLAUDE_CODE_TMUX_TRUECOLOR"),
          "art": os.environ.get("CLAUDEF_ART")}
pathlib.Path(os.environ["RECORD"]).write_text(json.dumps(record))
if "--no-session-persistence" in sys.argv:
    pathlib.Path(os.environ["HOME"], "repair-called").touch()
    if os.environ.get("REPAIR_FIX"):
        pathlib.Path(os.environ["HOME"], "patch-mode").write_text("ok")
    sys.exit(int(os.environ.get("REPAIR_EXIT", "0")))
'''
FAKE_PATCHER = '''import os, pathlib, shutil, sys
home = pathlib.Path(os.environ["HOME"])
with (home / "builds").open("a") as log:
    log.write("build\\n")
mode = (home / "patch-mode").read_text()
if mode == "fail":
    sys.exit("patch-startup: fake unsupported release")
stock, output = map(pathlib.Path, sys.argv[1:])
output.parent.mkdir(parents=True, exist_ok=True)
shutil.copyfile(stock, output)
output.chmod(0o755)
if mode == "invalid":
    output.write_text("#!/bin/sh\\nexit 9\\n")
'''


class WrapperTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name).resolve()
        self.repo = self.home / "repo"
        self.profile = self.repo / "claude/.config/claudef"
        self.profile.mkdir(parents=True)
        self.patcher = self.profile / "patch-startup.py"
        self.patcher.write_text(FAKE_PATCHER)
        (self.profile / "settings.json").write_text("{}")
        (self.profile / ".claude-plugin").mkdir()
        (self.profile / ".claude-plugin/plugin.json").write_text("{}")
        agents = self.repo / "agents"
        agents.mkdir()
        (agents / "communication.md").write_text("shared instructions\n")
        (agents / "startup-art.ansi").write_text("art")
        (self.profile / "communication.md").symlink_to(agents / "communication.md")
        tests = self.repo / "claude/tests"
        tests.mkdir()
        (tests / "test_repair.py").write_text(
            'import os, unittest\nclass RepairTests(unittest.TestCase):\n'
            ' def test_repair(self): self.assertNotIn("TESTS_FAIL", os.environ)\n')
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.stock = self.home / "versions/2.1.332"
        self.stock.parent.mkdir()
        self.executable(self.stock, FAKE_CLAUDE)
        (self.bin / "claude").symlink_to(self.stock)
        self.executable(self.bin / "git", '#!/bin/sh\nprintf "%s\\n" "$FAKE_REPO"\n')
        self.cache = self.home / ".cache/claudef/bin"
        self.cache.mkdir(parents=True)
        self.mode("fail")
        self.env = dict(os.environ, HOME=str(self.home), CLAUDEF_PROFILE=str(self.profile),
                        XDG_CACHE_HOME=str(self.home / ".cache"),
                        XDG_STATE_HOME=str(self.home / ".local/state"),
                        PATH=str(self.bin) + os.pathsep + os.environ["PATH"],
                        RECORD=str(self.home / "record"), FAKE_REPO=str(self.repo),
                        CLAUDE_CONFIG_DIR="should-be-unset")
        for name in ("TMUX_PANE", "CLAUDEF_ART", "CLAUDE_CODE_TMUX_TRUECOLOR"):
            self.env.pop(name, None)

    def executable(self, path, text):
        path.write_text(text)
        path.chmod(0o755)

    def mode(self, mode):
        (self.home / "patch-mode").write_text(mode)

    def prior(self, version="2.1.331"):
        binary = self.cache / version
        self.executable(binary, FAKE_CLAUDE)
        # Older than the patcher is still a valid last-good build.
        os.utime(binary, (1, 1))
        (self.cache / ".last-good").write_text(version + "\n")
        return binary

    def launch(self, *args, interactive=True):
        if interactive:
            master, slave = pty.openpty()
            try:
                result = subprocess.run([str(WRAPPER), *args], env=self.env,
                                        stdin=slave, stdout=slave, stderr=subprocess.PIPE,
                                        text=True, timeout=30)
            finally:
                os.close(slave)
                os.close(master)
        else:
            result = subprocess.run([str(WRAPPER), *args], env=self.env,
                                    capture_output=True, text=True, timeout=30)
        return result

    def record(self):
        return json.loads((self.home / "record").read_text())

    def assert_profile(self, record):
        args = record["args"]
        for flag, value in (("--settings", str(self.profile / "settings.json")),
                            ("--setting-sources", "user,project,local"),
                            ("--plugin-dir", str(self.profile)),
                            ("--system-prompt-snapshot", "off")):
            self.assertEqual(args[args.index(flag) + 1], value)
        prompt = Path(args[args.index("--append-system-prompt-file") + 1])
        self.assertEqual(prompt.read_text(), "shared instructions\n")
        self.assertIn("--dangerously-skip-permissions", args)
        self.assertIsNone(record["config"])

    def test_fallback_keeps_profile_and_does_not_repeat_build(self):
        previous = self.prior()
        for _ in range(2):
            result = self.launch("--resume", "session")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Claude 2.1.332 could not be patched; using last-good patched Claude 2.1.331", result.stderr)
            self.assertIn("`claudef repair` in a separate thread to get the latest Claude features", result.stderr)
            record = self.record()
            self.assertEqual(record["binary"], str(previous))
            self.assertEqual(record["args"][-2:], ["--resume", "session"])
            self.assert_profile(record)
            self.assertEqual(record["truecolor"], "1")
            self.assertTrue(record["art"].endswith("startup-art.ansi"))
        self.assertEqual((self.home / "builds").read_text(), "build\n")
        self.assertFalse((self.home / "repair-called").exists())

    def test_no_last_good_runs_current_stock_with_profile(self):
        result = self.launch("hello")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("no valid last-good build exists; running current stock Claude 2.1.332 with your profile intact", result.stderr)
        self.assertIn("`claudef repair` in a separate thread", result.stderr)
        self.assertEqual(self.record()["binary"], str(self.bin / "claude"))
        self.assert_profile(self.record())

    def test_invalid_last_good_is_not_run(self):
        self.prior()
        self.env["INVALID_BINARY"] = "8"
        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("no valid last-good", result.stderr)
        self.assertEqual(self.record()["binary"], str(self.bin / "claude"))

    def test_last_good_without_metadata_is_discovered(self):
        previous = self.prior()
        (self.cache / ".last-good").unlink()
        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.record()["binary"], str(previous))

    def test_failed_rebuild_of_same_release_uses_existing_good_copy(self):
        previous = self.prior("2.1.332")
        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.record()["binary"], str(previous))
        self.assertIn("using last-good patched Claude 2.1.332", result.stderr)

    def test_changed_patcher_retries_failed_release(self):
        self.prior()
        self.launch()
        self.mode("ok")
        future = time.time() + 2
        os.utime(self.patcher, (future, future))
        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.home / "builds").read_text(), "build\nbuild\n")
        self.assertEqual(self.record()["binary"], str(self.cache / "2.1.332"))
        self.assertFalse((self.cache / "2.1.332.failed").exists())

    def test_current_build_is_reused_after_validation(self):
        self.mode("ok")
        for _ in range(2):
            result = self.launch("--continue")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("could not be patched", result.stderr)
            self.assertEqual(self.record()["binary"], str(self.cache / "2.1.332"))
            self.assert_profile(self.record())
        self.assertEqual((self.home / "builds").read_text(), "build\n")

    def test_invalid_new_build_falls_back_and_is_not_retried(self):
        previous = self.prior()
        self.mode("invalid")
        for _ in range(2):
            result = self.launch()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.record()["binary"], str(previous))
        self.assertEqual((self.home / "builds").read_text(), "build\n")

    def test_headless_and_subcommand_launches_unchanged(self):
        self.prior()
        for args, interactive in ((("-p", "hello"), True), (("--version",), True),
                                  (("plugin", "list"), True), (("hello",), False)):
            result = self.launch(*args, interactive=interactive)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, "")
            if args != ("--version",):
                record = self.record()
                self.assertEqual(record["binary"], str(self.bin / "claude"))
                self.assertEqual(record["args"][-len(args):], list(args))
                self.assert_profile(record)
                self.assertIsNone(record["truecolor"])
        self.assertFalse((self.home / "builds").exists())
        self.assertFalse((self.home / "repair-called").exists())

    def test_repair_dispatch_and_successful_rebuild(self):
        self.prior()
        self.launch()  # A failure marker must not suppress explicit repair.
        self.env["REPAIR_FIX"] = "1"
        result = self.launch("repair", interactive=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Restart your claudef session", result.stderr)
        record = self.record()
        self.assertEqual(record["binary"], str(self.stock))
        self.assertIn("-p", record["args"])
        self.assertIn("--safe-mode", record["args"])
        self.assertIn("--strict-mcp-config", record["args"])
        self.assertEqual(record["args"][-2], "--")
        self.assertNotIn("--plugin-dir", record["args"])
        self.assertIn("You may edit ONLY", record["args"][-1])
        self.assertIn("Do not commit", record["args"][-1])
        self.assertTrue((self.cache / "2.1.331").exists())
        self.assertTrue((self.cache / "2.1.332").is_file())
        self.assertEqual((self.cache / ".last-good").read_text(), "2.1.332\n")
        self.assertFalse((self.cache / "2.1.332.failed").exists())
        self.assertEqual((self.home / "builds").read_text(), "build\nbuild\n")

    def test_repair_ai_failure_propagates_without_rebuild(self):
        self.env["REPAIR_EXIT"] = "23"
        result = self.launch("repair", interactive=False)
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertFalse((self.home / "builds").exists())
        self.assertNotIn("Restart", result.stderr)

    def test_repair_test_failure_propagates_without_rebuild(self):
        self.env["TESTS_FAIL"] = "1"
        result = self.launch("repair", interactive=False)
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.home / "builds").exists())
        self.assertNotIn("Restart", result.stderr)

    def test_repair_build_failure_propagates_and_keeps_good(self):
        previous = self.prior()
        result = self.launch("repair", interactive=False)
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertTrue(previous.exists())
        self.assertIn("build or executable validation failed", result.stderr)
        self.assertNotIn("Restart", result.stderr)

    def test_repair_validates_even_if_patcher_reports_success(self):
        self.prior()
        self.mode("invalid")
        result = self.launch("repair", interactive=False)
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertIn("build or executable validation failed", result.stderr)
        self.assertNotIn("Restart", result.stderr)

    def test_repair_rejects_extra_arguments(self):
        result = self.launch("repair", "unexpected", interactive=False)
        self.assertEqual(result.returncode, 2)
        self.assertIn("Usage: claudef repair", result.stderr)
        self.assertFalse((self.home / "repair-called").exists())


if __name__ == "__main__":
    unittest.main()
