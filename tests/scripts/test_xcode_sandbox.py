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
    if tool == "XcodeListSchemes": return '["Publish"]'
    if tool == "BuildProject" and (x.ROOT / ".release-request").exists():
        note("release " + (x.ROOT / ".release-request").read_text())
        (x.ROOT / ".release-request").unlink()
    if tool == "RunSomeTests":
        with open(log + ".tested", "a") as f: f.write(" ".join(t["testIdentifier"] for t in (arguments or {}).get("tests", [])) + "\n")
        if os.environ.get("EDITS"):
            with open(x.ROOT / os.environ["EDITS"], "a") as f: f.write("// edited\n")
        if len((arguments or {}).get("tests", [])) > int(os.environ.get("HOLDS", "99")): return ""
        if os.environ.get("FAILS"): return json.dumps({"summary": "1 test", "counts": {"passed": 0, "failed": 1}})
    if tool == "RunSomeTests": return json.dumps({"summary": "1 test", "counts": {"passed": 1, "failed": 0}})
    return ""
x.call = call
real_sleep = time.sleep
x.time.sleep = lambda s: real_sleep(min(s, 0.1))
sys.exit(x.main())
'''


class WithFakeXcode(unittest.TestCase):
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
                 "SANDSHELL_PASSES": str(self.dir / "passes.json"), "SANDSHELL_XCODE_LOCK": str(self.dir / "lock"), "SANDSHELL_DEBUG_RUN": str(self.dir / "run.json"), **env})
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        return process

    def do(self, session, *arguments, **env):
        process = self.start(session, *arguments, **env)
        output, _ = process.communicate(timeout=30)
        return process.returncode, output


class SharingXcode(WithFakeXcode):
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
        self.assertIn("Your debug app closes", output)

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


class TestingWhatChanged(WithFakeXcode):
    """In a repository of its own, with a copy of the script."""

    def setUp(self):
        super().setUp()
        self.repo = self.dir / "repo"
        self.write("scripts/xcode-sandbox.py", SCRIPT.read_text())
        self.write("project.yml", 'MARKETING_VERSION: "1.0.0"\n')
        self.write("remote/web/style.css", "p {}\n")
        self.write("Sandshell/Boat.swift", "struct Boat {\n    var sails = 1\n}\n")
        self.write("Sandshell/Whale.swift", "final class Whale {}\n\nextension URL {\n    var isWhale: Bool { true }\n}\n")
        self.write("Sandshell/Quiet.swift", "enum Quiet {}\n")
        for name, body in {"Boat": "Boat()", "Whale": "Whale()", "Link": "url.isWhale", "Page": "ChatWebTranscript()",
                           "A": "", "B": "", "C": "", "D": ""}.items():
            self.write(f"tests/SandshellTests/{name}Tests.swift",
                       f"struct {name}Tests {{\n    @Test func works() {{ {body} }}\n}}\n")
        self.git("init", "-q", "-b", "main")
        self.commit()

    def write(self, path, text):
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def git(self, *arguments):
        return subprocess.run(["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@example.com",
                               *arguments], check=True, capture_output=True, text=True).stdout

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "x")

    def x(self, *arguments, **env):
        self.log.write_text("")
        tested = self.dir / "log.tested"
        tested.write_text("")
        code, output = self.do("a", *arguments, SCRIPT=str(self.repo / "scripts/xcode-sandbox.py"), **env)
        return code, output, sorted(tested.read_text().split())

    def age(self, hours):
        passes = json.loads((self.dir / "passes.json").read_text())
        for run in passes.values():
            run["at"] -= hours * 3600
        (self.dir / "passes.json").write_text(json.dumps(passes))

    def test_the_suites_that_name_what_changed(self):
        self.assertEqual(self.x("test")[0], 0)
        for path, suites in {"Sandshell/Boat.swift": ["BoatTests"], "Sandshell/Whale.swift": ["LinkTests", "WhaleTests"],
                             "remote/web/style.css": ["PageTests"], "tests/SandshellTests/ATests.swift": ["ATests"]}.items():
            before = (self.repo / path).read_text()
            self.write(path, before + "\n")
            code, output, tested = self.x("test", "--changed")
            self.assertEqual((code, tested), (0, suites), output)
            self.write(path, before)

    def test_committed_or_new_counts_as_changed(self):
        self.x("test")
        self.write("Sandshell/Boat.swift", "struct Boat {}\n")
        self.commit()
        self.write("Sandshell/New.swift", "struct New {}\n")
        self.write("tests/SandshellTests/NewTests.swift", "struct NewTests {\n    @Test func a() { New() }\n}\n")
        self.assertEqual(self.x("test", "--changed")[2], ["BoatTests", "NewTests"])

    def test_a_batch_that_outgrows_xcodes_minute_is_run_in_parts(self):
        code, output, _ = self.x("test", HOLDS="3")
        self.assertEqual(code, 0, output)
        runs = [line.split() for line in (self.dir / "log.tested").read_text().splitlines()]
        answered = [suite for run in runs if len(run) <= 3 for suite in run]
        self.assertEqual(sorted(answered), ["ATests", "BTests", "BoatTests", "CTests", "DTests", "LinkTests", "PageTests", "WhaleTests"], "each once")
        self.assertIn("4 tests in 4 batches", output)
        code, output, _ = self.x("test", HOLDS="0")
        self.assertNotEqual(code, 0, "a suite with no answer at all is no pass")
        self.assertIn("No result for", output)

    def test_a_deleted_file_is_for_the_suites_that_named_it(self):
        self.x("test")
        (self.repo / "Sandshell/Boat.swift").unlink()
        self.assertEqual(self.x("test", "--changed")[2], ["BoatTests"])

    def test_it_says_what_no_suite_names(self):
        self.x("test")
        self.write("Sandshell/Quiet.swift", "enum Quiet { case a }\n")
        code, output, tested = self.x("test", "--changed")
        self.assertEqual((code, tested), (0, []))
        self.assertIn("No suite names these: Sandshell/Quiet.swift", output)

    def test_everything_when_theres_nothing_to_go_by_or_most_of_it_changed(self):
        self.assertEqual(len(self.x("test", "--changed")[2]), 8, "no pass on record")
        self.assertEqual(self.x("test", "--changed")[2], [], "that was a full pass")
        self.write("project.yml", 'MARKETING_VERSION: "1.0.1"\n')
        self.assertEqual(self.x("test", "--changed")[2], [], "a new version is nothing to test")
        self.write("project.yml", 'MARKETING_VERSION: "1.0.1"\nother: 1\n')
        self.assertEqual(len(self.x("test", "--changed")[2]), 8)
        for name in "ABCDE":
            self.write(f"tests/SandshellTests/{name}Tests.swift", f"struct {name}Tests {{\n    @Test func b() {{}}\n}}\n")
        self.write("Sandshell/Boat.swift", "struct Boat {}\n")
        self.assertEqual(len(self.x("test", "--changed")[2]), 9)

    def test_an_edit_during_a_full_pass_is_a_change_since(self):
        self.x("test", EDITS="Sandshell/Boat.swift")
        self.assertEqual(self.x("test", "--changed")[2], ["BoatTests"])

    def test_a_full_pass_is_due_after_a_day_with_changes(self):
        self.assertIn("none on record", self.x("status")[1])
        self.assertEqual(len(self.x("test", "--if-due")[2]), 8)
        self.age(25)
        self.assertEqual(self.x("test", "--if-due")[2], [], "nothing changed")
        self.write("Sandshell/Boat.swift", "struct Boat {}\n")
        self.assertIn("1 file changed since. One is due", self.x("status")[1])
        self.assertIn("One is due", self.x("test", "ATests")[1])
        self.assertEqual(len(self.x("test", "--if-due", FAILS="1")[2]), 8)
        self.assertIn("A full run failed since", self.x("status")[1])
        self.assertEqual(self.x("test", "--if-due")[2], [], "not again for a day")
        self.age(25)
        self.assertEqual(len(self.x("test", "--if-due")[2]), 8)
        self.assertNotIn("failed", self.x("status")[1])

    def test_a_release_is_of_code_that_passed(self):
        def releases():
            code, output, _ = self.x("release", "1.0.1")
            return code == 0 and "release 1.0.1" in self.log.read_text()
        self.assertFalse(releases())
        self.x("test")
        self.assertTrue(releases())
        self.write("Sandshell/Boat.swift", "struct Boat {}\n")
        self.assertFalse(releases())
        self.x("test", "--changed", FAILS="1")
        self.assertFalse(releases())
        self.x("test", "--changed")
        self.commit()
        self.assertTrue(releases(), "committing what was tested changes nothing")

    def test_your_staged_work_is_left_alone(self):
        self.write("Sandshell/Boat.swift", "struct Boat {}\n")
        self.git("add", "Sandshell/Boat.swift")
        self.write("Sandshell/Whale.swift", "class Whale {}\n")
        before = self.git("status", "--porcelain")
        self.x("test")
        self.assertEqual(self.git("status", "--porcelain"), before)


if __name__ == "__main__":
    unittest.main()
