"""How sessions share Xcode (scripts/xcode-sandbox.py), against a fake Xcode:
  python3 -B -m unittest discover tests/scripts
Each session is a real process, so the lock is the real one."""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/xcode-sandbox.py"

# The script, its calls to Xcode written to a log instead.
FAKE = r'''
import importlib.util, json, os, sys, time
spec = importlib.util.spec_from_file_location("xcode_sandbox", os.environ["SCRIPT"])
x = importlib.util.module_from_spec(spec)
spec.loader.exec_module(x)
log, busy = os.environ["LOG"], os.environ["LOG"] + ".busy"
def note(what):
    with open(log, "a") as f: f.write(what + "\n")
def call(tool, arguments=None):
    if tool == "XcodeListWorkspaces":
        return "* workspaceIdentifier: w1, workspacePath: /x/Sandshell.xcodeproj"
    if tool == "GetBuildLog":
        return json.dumps({"buildResult": "The build succeeded", "buildIsRunning": False, "buildLogEntries": []})
    if tool == "RunSomeTests" and os.path.exists(busy):
        os.remove(busy)
        return '{"data": "Tests are already running. Please wait for the current test run to complete.", "type": "error"}'
    who = os.environ["SANDSHELL_SESSION"]
    note(f"{who} {tool} begins")
    time.sleep(float(os.environ.get("TAKES", "0")))
    note(f"{who} {tool} ends")
    if tool == "RunProject": return os.environ.get("OPENS", '{"runResult":"The app was launched successfully."}')
    if tool == "RunSomeTests": return json.dumps({"summary": "1 test", "counts": {"passed": 1, "failed": 0}})
    return ""
x.call = call
real_sleep = time.sleep
x.time.sleep = lambda s: real_sleep(min(s, 0.1))
sys.exit(x.main())
'''


class SharingXcode(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)
        self.log = self.dir / "log"
        self.log.touch()

    def start(self, session, *arguments, **env):
        process = subprocess.Popen(
            [sys.executable, "-B", "-c", FAKE, *arguments], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            env={**os.environ, "SCRIPT": str(SCRIPT), "LOG": str(self.log), "SANDSHELL_SESSION": session,
                 "SANDSHELL_XCODE_LOCK": str(self.dir / "lock"), "SANDSHELL_DEBUG_RUN": str(self.dir / "run.json"), **env})
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        return process

    def do(self, session, *arguments, **env):
        process = self.start(session, *arguments, **env)
        output, _ = process.communicate(timeout=30)
        return process.returncode, output

    def test_builds_and_tests_take_turns(self):
        sessions = [self.start(name, "test", "FooTests", TAKES="0.2") for name in "abcd"]
        outputs = [p.communicate(timeout=30)[0] for p in sessions]
        self.assertEqual([p.returncode for p in sessions], [0] * 4, outputs)
        lines = self.log.read_text().splitlines()
        self.assertEqual(len(lines), 16)
        # Each one's build and tests with nobody else's between.
        for i in range(0, 16, 4):
            self.assertEqual(len({line.split()[0] for line in lines[i:i + 4]}), 1, lines)
        self.assertTrue(any("Waiting for Xcode: " in o and "testing FooTests" in o for o in outputs), outputs)

    def test_a_killed_session_leaves_xcode_free(self):
        stuck = self.start("a", "build", TAKES="60")
        while "begins" not in self.log.read_text():
            time.sleep(0.05)
        stuck.kill()
        stuck.wait()
        self.assertEqual(self.do("b", "build")[0], 0)

    def test_one_debug_app_and_builds_go_on(self):
        self.assertEqual(self.do("a", "run", "the page bar")[0], 0)
        opened = self.log.read_text()
        for refused in (["run", "mine"], ["stop"], ["call", "RunProject"], ["call", "StopProject"]):
            code, output = self.do("b", *refused)
            self.assertEqual(code, 1, refused)
            self.assertIn("the page bar", output)
        self.assertEqual(self.log.read_text(), opened, "nothing reached Xcode")
        self.assertEqual(self.do("b", "build")[0], 0)
        self.assertIn("the page bar", self.do("b", "status")[1])
        self.assertEqual(self.do("a", "stop")[0], 0)
        self.assertEqual(self.do("b", "run", "mine")[0], 0)

    def test_tests_wait_for_anothers_debug_app(self):
        self.do("a", "run", "the page bar")
        for command in (["test", "FooTests"], ["call", "RunSomeTests", "{}"]):
            waiting = self.start("b", *command)
            time.sleep(0.8)
            self.assertIsNone(waiting.poll(), command)
            self.assertNotIn("b RunSomeTests", self.log.read_text())
            # It waits without holding Xcode.
            self.assertEqual(self.do("c", "build")[0], 0)
            self.do("a", "stop")
            output, _ = waiting.communicate(timeout=30)
            self.assertEqual(waiting.returncode, 0, output)
            self.assertIn("The tests wait: ", output)
            self.assertIn("b RunSomeTests ends", self.log.read_text())
            self.log.write_text("")
            self.do("a", "run", "the page bar")

    def test_your_own_debug_app_doesnt_hold_your_tests(self):
        self.do("a", "run", "the page bar")
        code, output = self.do("a", "test", "FooTests")
        self.assertEqual(code, 0, output)
        self.assertIn("Your debug app may close", output)

    def test_waiting_for_the_debug_app(self):
        self.do("a", "run", "first")
        waiting = self.start("b", "run", "second", "--wait")
        time.sleep(0.6)
        self.assertIsNone(waiting.poll())
        self.do("a", "stop")
        self.assertEqual(waiting.wait(timeout=30), 0)
        self.assertEqual(json.loads((self.dir / "run.json").read_text())["why"], "second")

    def test_past_its_time_or_taken_it_changes_hands(self):
        self.do("a", "run", "first")
        self.assertEqual(self.do("b", "run", "second", "--take")[0], 0)
        run = json.loads((self.dir / "run.json").read_text())
        (self.dir / "run.json").write_text(json.dumps({**run, "until": time.time() - 1}))
        self.assertEqual(self.do("c", "run", "third")[0], 0)

    def test_one_that_didnt_open_is_nobodys(self):
        self.assertEqual(self.do("a", "run", "first", OPENS='{"buildErrors":["no"]}')[0], 1)
        self.assertIn("nobody's", self.do("b", "status")[1])

    def test_waits_for_tests_already_running(self):
        (self.dir / "log.busy").touch()
        code, output = self.do("a", "test", "FooTests")
        self.assertEqual(code, 0, output)
        self.assertIn("Waiting for the tests", output)


if __name__ == "__main__":
    unittest.main()
