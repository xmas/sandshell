"""A release is built once: scripts/release.sh --prepare, then --publish, and
scripts/xcode-release.sh asking between them. In repositories of its own, with
the Mac's tools and GitHub faked:
  python3 -B -m unittest discover tests/scripts"""
import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"

CASK = '''cask "sandshell" do
  version "1.0.0"
  sha256 "0000"
  url "https://example.com/sandshell-v#{version}/Sandshell-#{version}.dmg"
end
'''
TOOLS = {
    "xcodegen": "",
    "hdiutil": "",
    "plutil": 'cat "$4"',
    "xcodebuild": '''for a in "$@"; do case "$a" in MARKETING_VERSION=*) v="${a#*=}" ;; esac; done
app=build-release/Build/Products/Release/Sandshell.app/Contents
mkdir -p "$app/Resources"; printf %s "$v" > "$app/Info.plist"
touch "$app/Resources/sandshell"; chmod +x "$app/Resources/sandshell"
[ -z "$EDITS" ] || echo edited >> "$EDITS"''',
    "gh": '''case "$1 $2" in
"release view") exit 1 ;;
"release create") cp "$6" "$UPLOADED" ;;
esac''',
    "osascript": '''[ -z "$MEANWHILE" ] || sh -c "$MEANWHILE"
echo "button returned:$ANSWER, gave up:false"''',
}


class Releasing(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name).resolve()
        self.log, self.repo, self.tap = self.dir / "log", self.dir / "app", self.dir / "homebrew-xmas"
        self.log.touch()
        for name, body in TOOLS.items():
            self.script(self.dir / "bin" / name, f'echo "{name} $*" >> "$LOG"\n{body}\n')
        for name in ("release.sh", "xcode-release.sh"):
            (self.repo / "scripts").mkdir(parents=True, exist_ok=True)
            shutil.copy(SCRIPTS / name, self.repo / "scripts" / name)
        # A DMG that's never the same twice, like a real one.
        self.script(self.repo / "scripts/make-dmg.sh",
                    'echo make-dmg >> "$LOG"; mkdir -p "$3"; date +%s%N > "$3/Sandshell-$2.dmg"; echo "$3/Sandshell-$2.dmg"\n')
        (self.repo / "scripts/dmg-background.png").touch()
        (self.repo / "project.yml").write_text('settings:\n    MARKETING_VERSION: "1.0.0"\n    OTHER: 1\n')
        (self.repo / "CHANGELOG.md").write_text("## v1.0.1 — boats\n- Boats\n")
        (self.repo / ".gitignore").write_text("build*/\ndist/\nSandshell-latest.dmg\n")
        (self.tap / "Casks").mkdir(parents=True)
        (self.tap / "Casks/sandshell.rb").write_text(CASK)
        for repo in (self.repo, self.tap):
            origin = self.dir / f"{repo.name}.git"
            subprocess.run(["git", "init", "-q", "--bare", "-b", "main", origin], check=True)
            self.git(repo, "init", "-q", "-b", "main")
            self.git(repo, "add", "-A")
            self.git(repo, "commit", "-qm", "x")
            self.git(repo, "remote", "add", "origin", str(origin))
            self.git(repo, "push", "-qu", "origin", "main")
        self.dmg = self.repo / "dist/Sandshell-1.0.1.dmg"

    def script(self, path, body):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/bash\n" + body)
        path.chmod(0o755)

    def env(self, **env):
        who = {f"GIT_{role}_{what}": value for role in ("AUTHOR", "COMMITTER")
               for what, value in (("NAME", "t"), ("EMAIL", "t@example.com"))}
        return {**os.environ, **who, "PATH": f"{self.dir / 'bin'}:{os.environ['PATH']}", "LOG": str(self.log), "LC_ALL": "C",
                "UPLOADED": str(self.dir / "uploaded.dmg"), "SANDSHELL_TAP_DIR": str(self.tap),
                "SANDSHELL_KITS_DIR": str(self.dir / "none"), "EDITS": "", "MEANWHILE": "", "ANSWER": "Publish", **env}

    def git(self, repo, *arguments):
        return subprocess.run(["git", "-C", str(repo), *arguments], check=True, capture_output=True, text=True,
                              env=self.env()).stdout.strip()

    def do(self, script, *arguments, **env):
        done = subprocess.run([str(self.repo / "scripts" / script), *arguments], text=True, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, env=self.env(**env))
        return done.returncode, done.stdout

    def builds(self):
        return sum(line.startswith("xcodebuild ") for line in self.log.read_text().splitlines())

    def assert_published(self, output):
        dmg = self.dmg.read_bytes()
        self.assertEqual((self.dir / "uploaded.dmg").read_bytes(), dmg, output)
        for ref, path in (("main", self.tap), ("main", self.repo), ("v1.0.1^{}", self.repo)):
            self.assertEqual(self.git(self.dir / f"{path.name}.git", "rev-parse", ref), self.git(path, "rev-parse", "HEAD"))
        cask = self.git(self.dir / "homebrew-xmas.git", "show", "main:Casks/sandshell.rb")
        self.assertIn('version "1.0.1"', cask)
        self.assertIn(f'sha256 "{hashlib.sha256(dmg).hexdigest()}"', cask)
        self.assertEqual(self.git(self.repo, "show", "HEAD:project.yml"), 'settings:\n    MARKETING_VERSION: "1.0.1"\n    OTHER: 1')
        self.assertEqual(self.git(self.repo, "status", "--porcelain"), "")

    def assert_untouched(self, output):
        self.assertFalse((self.dir / "uploaded.dmg").exists(), output)
        self.assertNotIn("release create", self.log.read_text())
        self.assertEqual(self.git(self.repo, "tag"), "")
        self.assertIn('"1.0.0"', (self.repo / "project.yml").read_text())
        self.assertEqual((self.tap / "Casks/sandshell.rb").read_text(), CASK)

    def test_what_was_asked_about_is_what_ships(self):
        code, output = self.do("xcode-release.sh", "--run", "1.0.1")
        self.assertEqual(code, 0, output)
        self.assertEqual(self.builds(), 1)
        self.assert_published(output)
        self.assertIn("RELEASE FINISHED 0", output)

    def test_cancel_publishes_nothing(self):
        code, output = self.do("xcode-release.sh", "--run", "1.0.1", ANSWER="Cancel")
        self.assertEqual(code, 1)
        self.assert_untouched(output)

    def test_refused_if_anything_moved_while_it_was_asked(self):
        commit = "git add -A && git commit -qm y"
        for change in ("echo '- More' >> CHANGELOG.md", "echo x > new.swift", f"echo x > new.swift && {commit}",
                       "echo x >> dist/Sandshell-1.0.1.dmg"):
            with self.subTest(change):
                code, output = self.do("xcode-release.sh", "--run", "1.0.1", MEANWHILE=f"cd {self.repo} && {change}")
                self.assertEqual(code, 1, output)
                self.assertIn("error: ", output)
                self.assert_untouched(output)
                self.git(self.repo, "reset", "-q", "--hard", "origin/main")
                self.git(self.repo, "clean", "-qfd")

    def test_refused_if_the_source_changed_as_it_built(self):
        code, output = self.do("release.sh", "--prepare", "1.0.1", EDITS="CHANGELOG.md")
        self.assertEqual(code, 1, output)
        self.assertIn("the source changed while it was building", output)
        self.assertIn("isn't prepared", self.do("release.sh", "--publish", "1.0.1")[1])
        self.assert_untouched(output)

    def test_preparing_needs_a_clean_tree_and_a_rehearsal_doesnt(self):
        (self.repo / "new.swift").touch()
        self.assertEqual(self.do("release.sh", "--prepare", "1.0.1")[0], 1)
        self.assertEqual(self.builds(), 0)
        code, output = self.do("release.sh", "--dry-run", "1.0.1")
        self.assertEqual(code, 0, output)
        self.assertEqual(self.do("release.sh", "--publish", "1.0.1")[0], 1, "a rehearsal's build isn't one to publish")
        self.assert_untouched(output)

    def test_notes_not_committed_yet_ship_with_it(self):
        (self.repo / "CHANGELOG.md").write_text("## v1.0.1 — ships\n- Ships\n")
        code, output = self.do("xcode-release.sh", "--run", "1.0.1")
        self.assertEqual(code, 0, output)
        self.assert_published(output)
        self.assertIn("Ships", self.git(self.repo, "show", "HEAD:CHANGELOG.md"))

    def test_all_in_one_go(self):
        code, output = self.do("release.sh", "1.0.1")
        self.assertEqual(code, 0, output)
        self.assertEqual(self.builds(), 1)
        self.assert_published(output)


if __name__ == "__main__":
    unittest.main()
