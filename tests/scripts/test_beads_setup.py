"""Commits name an issue, and claims a session (scripts/git-hooks/commit-msg,
scripts/bd-actor):  python3 -B -m unittest discover tests/scripts"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"


class Scratch(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)


class CommitMessage(Scratch):
    def check(self, message, bd="echo found"):
        """Whether the hook takes `message`, with a bd that answers `bd`."""
        (self.dir / "message").write_text(message)
        fake = self.dir / "bd"
        fake.write_text(f"#!/bin/sh\n{bd}\n")
        fake.chmod(0o755)
        return subprocess.run([SCRIPTS / "git-hooks/commit-msg", self.dir / "message"], capture_output=True,
                              env={"PATH": f"{self.dir}:/usr/bin:/bin"}).returncode == 0

    def test_taken(self):
        for message in ("Fix it. xmas-sandshell-abc", "Fix it\n\nxmas-sandshell-49f.5.", "Release 0.2.72", "Merge branch x",
                        'Revert "Fix it"', "fixup! Fix it", "Tidy\n\nNo-Issue: a typo in a comment"):
            self.assertTrue(self.check(message), message)

    def test_refused(self):
        for message in ("Fix it", "Released it", "Tidy\n\nNo-Issue:", "Tidy\n# xmas-sandshell-abc",
                        "Tidy\n# ---- >8 ----\n+xmas-sandshell-abc"):
            self.assertFalse(self.check(message), message)

    def test_an_id_bd_doesnt_know(self):
        self.assertFalse(self.check("Fix it. xmas-sandshell-abc", bd='echo "Issue $2 not found"; exit 1'))
        self.assertTrue(self.check("Fix it. xmas-sandshell-abc", bd="echo database is locked; exit 1"))


class Actor(Scratch):
    def actor(self, session, chats):
        (self.dir / "state.json").write_text(json.dumps({"folders": [{"sessions": chats}]}))
        env = {**os.environ, "SANDSHELL_STATE": str(self.dir / "state.json"), "SANDSHELL_BD_ACTORS": str(self.dir / "names.json")}
        env.pop("SANDSHELL_SESSION", None)
        if session:
            env["SANDSHELL_SESSION"] = session
        return subprocess.run([SCRIPTS / "bd-actor"], capture_output=True, text=True, env=env).stdout.strip()

    def test_the_sidebars_name_and_it_sticks(self):
        new = {"id": "AAAA1111-0", "name": "New Claude Session"}
        self.assertEqual(self.actor("AAAA1111-0", [new]), "Session AAAA1111")
        self.assertEqual(self.actor("AAAA1111-0", [{**new, "generatedName": "Fix the rail"}]), "Fix the rail")
        self.assertEqual(self.actor("AAAA1111-0", [{**new, "name": "Renamed"}]), "Fix the rail")

    def test_no_two_alike(self):
        chats = [{"id": "AAAA1111-0", "name": "Rail"}, {"id": "BBBB2222-0", "name": "Rail"}]
        self.assertEqual([self.actor(c["id"], chats) for c in chats], ["Rail", "Rail (BBBB)"])

    def test_outside_sandshell_bd_uses_its_own(self):
        self.assertEqual(self.actor(None, []), "")


if __name__ == "__main__":
    unittest.main()
