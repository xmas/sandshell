#!/usr/bin/env python3
"""Build and test from inside a sandbox, through the Mac's Xcode.

The sandbox is Linux, with no Swift. The user registers Xcode's MCP bridge once
(`sbx mcp add xcode --command xcrun --args mcpbridge`) and loads it into the
sandbox (`sbx mcp load xcode --sandbox <name>`); sbx's gateway then carries it
here. A chat doesn't get these as tools (docs/extensions.md), so this speaks
MCP to the gateway itself, through the sandbox's proxy.

  scripts/xcode-sandbox.py build                build app and tests; errors listed
  scripts/xcode-sandbox.py test                 build, then every test, in batches
  scripts/xcode-sandbox.py test FooTests ...    build, then these suites or tests
  scripts/xcode-sandbox.py test --changed       build, then the suites for what
                                                changed since the last full pass
                                                (--list: only say which)
  scripts/xcode-sandbox.py test --if-due        every test, if the last full pass
                                                is over a day old
  scripts/xcode-sandbox.py log [warning]        the last build's issues
  scripts/xcode-sandbox.py status               who has Xcode, and the debug app
  scripts/xcode-sandbox.py run "what for"       build and open the debug app (only
                                                when the user asked); it's yours
                                                until `stop`, or for 30 minutes
                                                (--wait: wait for its turn;
                                                --take: the user said to take it)
  scripts/xcode-sandbox.py stop                 close it and let it go
  scripts/xcode-sandbox.py release 1.2.3        start a release on the Mac (Publish
                                                scheme) of code that passed
                                                `test --changed` or `test`; it
                                                asks there first
  scripts/xcode-sandbox.py tools                what Xcode offers
  scripts/xcode-sandbox.py call Tool '{json}'   any tool

Exits non-zero unless the build succeeded and the tests really passed. Never
trust a quiet answer: a build returns an empty response, and a first test run
after one can too, so results come from the build log and a run's own summary.
The gateway ends a call at about a minute while Xcode carries on, so a test run
longer than that reads as no result: run fewer suites.

Several sessions share the checkout and the one Xcode, so they take turns:
anything that builds, tests, launches or switches schemes waits for the one
before it (a lock this sandbox's sessions share). The debug app has one owner at
a time, written where every session on the folder sees it. Editing and building
go on meanwhile; tests build, then wait for it to be let go of, since the app
that hosts them has the debug app's bundle id and closes it. A build has
everyone's edits in it, finished or not.

A full pass takes minutes, so it's for about once a day: it's recorded with the
files it tested, committed or not. `test --changed` compares with those, and
picks the suites that name what the changed files declare (or runs everything,
when that's most of them). That's a guess at reach, not a proof: the daily pass
is what finds the rest.

It drives the user's real Xcode, which must have Sandshell.xcodeproj open. A
new source file needs `xcodegen generate` on the Mac first.
"""
import fcntl
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

GATEWAY = "http://mcp-gateway.docker.internal/"  # resolves only through the proxy
PROJECT = "Sandshell.xcodeproj"
TARGET = "SandshellTests"
SESSION_FILE = Path("/tmp/sandshell-xcode-session")
TIMEOUT = 570

ROOT = Path(__file__).resolve().parent.parent
LOCK_FILE = Path(os.environ.get("SANDSHELL_XCODE_LOCK", "/tmp/sandshell-xcode.lock"))
DEBUG_RUN = Path(os.environ.get("SANDSHELL_DEBUG_RUN", ROOT / ".sandshell/xcode/debug-run.json"))
DEBUG_RUN_MINUTES = 30
QUEUE_MINUTES = 30
PASSES = Path(os.environ.get("SANDSHELL_PASSES", ROOT / ".sandshell/xcode/passes.json"))
FULL_PASS_HOURS = 24
MOST = 0.6  # of the suites picked: a full pass costs little more, and is a new one to go by
# What the tests test, and which suites a file that isn't Swift is for.
TESTED = ["Sandshell", "tests/SandshellTests", "tests/scripts", "remote", "kits", "scripts", "project.yml"]
READ_BY = {"remote/web/": r"webView|ChatWebTranscript|remote/web", "remote/": r"fake-acp-agent",
           "kits/": r"\bkits?/|KitStore|sandshell-hold", "scripts/": r"\bscripts/"}
# Reading Xcode disturbs nobody; every other tool waits its turn.
READ_ONLY = re.compile(r"Get|XcodeList|DocumentationSearch$|LocalizationStatus$|StringCatalogRead")


def say(text):
    print(text, flush=True)


def clock(seconds):
    return time.strftime("%H:%M", time.localtime(seconds))


def me():
    """This session: its id, and its name in Sandshell's sidebar."""
    session = os.environ.get("SANDSHELL_SESSION") or os.environ.get("CLAUDE_CODE_SESSION_ID") or f"pid {os.getppid()}"
    return {"session": session, "name": session_name(session)}


def session_name(session):
    try:
        pending = [json.loads((ROOT / ".sandshell/state.json").read_text())]
    except (OSError, ValueError):
        return session[:8]
    while pending:
        item = pending.pop()
        if isinstance(item, dict):
            if str(item.get("id", "")).lower() == session.lower():
                name = item.get("name") or ""
                # Until it's renamed, the sidebar shows what the chat's about.
                return (item.get("generatedName") if name.startswith("New ") else name) or name or session[:8]
            pending.extend(item.values())
        elif isinstance(item, list):
            pending.extend(item)
    return session[:8]


class Turn:
    """Xcode, for one session's command at a time. The system lets go of the
    lock when the process ends, however it ends."""

    def __init__(self, doing):
        self.doing = doing

    def __enter__(self):
        self.file = open(LOCK_FILE, "a+")
        started, told = time.time(), None
        while True:
            try:
                fcntl.flock(self.file, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                holder = Turn.holder() or "another session"
                if holder != told:
                    say(f"Waiting for Xcode: {holder}")
                    told = holder
                if time.time() - started > QUEUE_MINUTES * 60:
                    sys.exit(f"Still waiting after {QUEUE_MINUTES} minutes: {holder}")
                time.sleep(0.5)
        if told:
            say(f"Xcode is free (waited {time.time() - started:.0f} s)")
        self.file.truncate(0)
        self.file.write(f"{me()['name']}: {self.doing} (since {clock(time.time())})")
        self.file.flush()
        return self

    def __exit__(self, *_):
        self.file.truncate(0)
        self.file.close()

    @staticmethod
    def holder():
        try:
            return LOCK_FILE.read_text().strip()
        except OSError:
            return ""


def debug_run():
    """Whose the debug app is, or None: let go of, or past its time."""
    try:
        run = json.loads(DEBUG_RUN.read_text())
        return run if run["until"] > time.time() else None
    except (OSError, ValueError, KeyError, TypeError):
        return None


def describe(run):
    return f"{run['name']} has the debug app until {clock(run['until'])}: {run['why']} (built {clock(run['since'])})"


def others_run():
    run = debug_run()
    return run if run and run["session"] != me()["session"] else None


def run_app(ws, why, wait=False, take=False):
    """Open the debug app as this session's; not over another's."""
    started, told = time.time(), False
    while True:
        with Turn("opening the debug app"):
            other = None if take else others_run()
            if not other:
                call("StopProject", {"workspaceIdentifier": ws})  # RunProject alone can leave the last copy open
                since = time.time()
                DEBUG_RUN.parent.mkdir(parents=True, exist_ok=True)
                DEBUG_RUN.write_text(json.dumps({**me(), "why": why, "since": since, "until": since + DEBUG_RUN_MINUTES * 60}))
                answer = call("RunProject", {"workspaceIdentifier": ws, "attachDebugger": True})
                if "launched successfully" in answer:
                    say(f"The debug app is open, yours until {clock(since + DEBUG_RUN_MINUTES * 60)}. `stop` when done.")
                    return True
                if not answer.strip():  # the gateway's minute ended first
                    if issues(ws, wait=True):
                        say("Built, with no word on whether it opened (GetConsoleOutput says). It's yours until you `stop`.")
                        return True
                DEBUG_RUN.unlink(missing_ok=True)
                say(f"The debug app didn't open: {answer[:1500]}")
                return False
        if not wait or time.time() - started > QUEUE_MINUTES * 60:
            say(describe(other))
            say("Edits made before it was built are in it: look at that one, or ask its session (SendMessage) to "
                "`stop`. `run --wait` waits; `run --take` only if the user says so.")
            return False
        if not told:
            say(f"Waiting: {describe(other)}")
            told = True
        time.sleep(5)


def stop_app(ws, take=False):
    with Turn("closing the debug app"):
        other = None if take else others_run()
        if other:
            say(f"Not stopped. {describe(other)}")
            return False
        say(call("StopProject", {"workspaceIdentifier": ws}))
        DEBUG_RUN.unlink(missing_ok=True)
        return True


def testing(ws, doing, work, build_first=True):
    """Run tests, but not under a debug app another session has open: whoever
    is looking at it could lose it. Broken code is told before the wait. `work`
    gets the files as they were before the build: an edit made meanwhile is a
    change since, whether or not these tests saw it."""
    told = False
    while True:
        with Turn(doing):
            tree = snapshot()
            if build_first and not build(ws):
                return False
            other = others_run()
            if not other:
                if debug_run():
                    say("Your debug app closes for these: tests run in an app with its bundle id. `run` opens it again.")
                return work(tree)
        if not told:
            say(f"The tests wait: {describe(other)}. They run once it's let go of, or its time is up.")
            told = True
        while others_run():
            time.sleep(5)


def status():
    with open(LOCK_FILE, "a+") as file:
        try:
            fcntl.flock(file, fcntl.LOCK_SH | fcntl.LOCK_NB)
            say("Xcode: free")
        except BlockingIOError:
            say(f"Xcode: {Turn.holder() or 'busy'}")
    run = debug_run()
    say(f"Debug app: {describe(run)}" if run else "Debug app: nobody's")
    say(full_pass_status())


# MARK: What has been tested


def git(*arguments, **env):
    return subprocess.run(["git", "-C", str(ROOT), *arguments], check=True, capture_output=True, text=True,
                          env={**os.environ, **env}).stdout


def snapshot():
    """The files as they are now, committed or not, as a git tree: made in an
    index of its own, so nobody's staged work is touched."""
    with tempfile.TemporaryDirectory() as folder:
        index = {"GIT_INDEX_FILE": str(Path(folder) / "index")}
        git("read-tree", "HEAD", **index)
        git("add", "-A", "--", *[p for p in TESTED if (ROOT / p).exists()], **index)
        return git("write-tree", **index).strip()


def changed_files(old, new):
    files = [f for f in git("diff", "--name-only", "--no-renames", "-z", old, new, "--", *TESTED).split("\0") if f]
    if "project.yml" in files:  # a release's version isn't a change to test
        lines = [l for l in git("diff", "-U0", old, new, "--", "project.yml").splitlines()
                 if re.match(r"[-+](?![-+]{2} )", l)]
        if all("MARKETING_VERSION:" in l for l in lines):
            files.remove("project.yml")
    return files


def passes():
    """{"full": the last full pass, "changed": the last of what changed since,
    "failed": a full run that didn't pass since}, each with its tree."""
    try:
        found = json.loads(PASSES.read_text())
        for run in found.values():
            git("cat-file", "-e", run["tree"] + "^{tree}")  # git drops what nothing points to, in time
        return found
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.CalledProcessError):
        return {}


def record(kind, tree, tests):
    """What a run of the tests came to. A full pass settles whatever came before."""
    kept = {} if kind == "full" else passes()
    kept[kind] = {"tree": tree, "head": git("rev-parse", "--short", "HEAD").strip(), "at": time.time(),
                  "name": me()["name"], "tests": tests}
    PASSES.parent.mkdir(parents=True, exist_ok=True)
    PASSES.write_text(json.dumps(kept, indent=1))


def full_pass_due():
    """Whether it's time for a full pass: a day since every test was run, passing or
    not (whoever ran it knows what failed), and something to test since."""
    known = passes()
    if any(time.time() - known[kind]["at"] < FULL_PASS_HOURS * 3600 for kind in ("full", "failed") if kind in known):
        return False
    return "full" not in known or bool(changed_files(known["full"]["tree"], snapshot()))


def full_pass_status():
    known = passes()
    full, failed = known.get("full"), known.get("failed")
    if not full:
        text = "Full test pass: none on record; `test` makes one"
    else:
        count = len(changed_files(full["tree"], snapshot()))
        text = (f"Full test pass: {time.strftime('%b %d, %H:%M', time.localtime(full['at']))}, at {full['head']}; "
                + (f"{count} file{'s' if count != 1 else ''} changed since" if count else "nothing changed since"))
    if full_pass_due():
        text += ". One is due: `test --if-due`"
    if failed:
        text += f"\nA full run failed since, {time.strftime('%b %d, %H:%M', time.localtime(failed['at']))} ({failed['tests']})"
    return text


TYPE = re.compile(r"^(?:@\w+(?:\([^)]*\))?\s+|(?:public|private|fileprivate|final|nonisolated|indirect)\s+)*"
                  r"(class|struct|enum|actor|protocol|typealias|extension)\s+(\w+)", re.M)
EXTENSION = re.compile(r"^(?:\w+ )*extension (\w+)[^\n]*\{\n(.*?)^\}", re.M | re.S)
MEMBER = re.compile(r"^    (?:@\w+ )*(?:\w+ )*(?:func|var|let) (\w+)", re.M)


def pick_suites(files, old):
    """The suites for `files` changed since tree `old`: those that name a type
    one declares or extends (or, extending a system type, what it adds). None:
    all of them. Then the files no suite names."""
    if "project.yml" in files:
        return None, []
    known, sources, tests = set(suites()), {}, {}
    for path in (ROOT / "Sandshell").rglob("*.swift"):
        sources[str(path.relative_to(ROOT))] = path.read_text()
    for path in (ROOT / "tests/SandshellTests").rglob("*.swift"):
        tests[str(path.relative_to(ROOT))] = path.read_text()
    ours = {name for text in sources.values() for kind, name in TYPE.findall(text) if kind != "extension"}
    of = {path: {name for _, name in TYPE.findall(text)} & known for path, text in tests.items()}

    def naming(pattern):
        found = re.compile(pattern)
        return set().union(*[of[path] for path, text in tests.items() if found.search(text)])

    picked, uncovered = set(), []
    for file in files:
        text = sources.get(file) or tests.get(file)
        if text is None and file.endswith(".swift"):  # deleted
            text = git("show", f"{old}:{file}")
        if file.endswith(".swift"):
            names = {name for kind, name in TYPE.findall(text) if kind != "extension" or name in ours}
            found = set(of.get(file, ())) | (naming(rf"\b(?:{'|'.join(sorted(names))})\b") if names else set())
            added = {member for name, body in EXTENSION.findall(text) if name not in ours for member in MEMBER.findall(body)}
            if added:
                found |= naming(rf"\.(?:{'|'.join(sorted(added))})\b")
        elif file.startswith("tests/scripts/"):
            continue  # Python's, run by `test --changed` itself
        else:
            found = next((naming(p) for prefix, p in READ_BY.items() if file.startswith(prefix)), set())
            if not found and file.startswith("scripts/"):
                continue
        if not found:
            uncovered.append(file)
        picked |= found
    return sorted(picked), uncovered


def test_changed(ws, tree, only_list=False):
    """The suites for what changed since the last full pass; every one, if that's most of them."""
    full = passes().get("full")
    files = changed_files(full["tree"], tree) if full else []
    picked, uncovered = pick_suites(files, full["tree"]) if full else (None, [])
    if not full:
        say("No full pass on record to go by: every suite.")
    elif picked is None:
        say("project.yml changed since the last full pass, which can change anything: every suite.")
    else:
        say(f"{len(files)} files changed since the full pass at {full['head']}; "
            f"{len(picked)} of {len(suites())} suites are for them" + (f": {', '.join(picked)}" if picked else ""))
        if uncovered:
            say(f"No suite names these: {', '.join(uncovered)}")
        if len(picked) > MOST * len(suites()):
            say("That's most of them: every suite, then.")
            picked = None
    if only_list:
        return True
    if any(f.startswith(("scripts/", "tests/scripts/")) for f in files):
        say("The scripts' own tests:")
        runs = [subprocess.Popen([sys.executable, "-B", str(f)], cwd=ROOT) for f in sorted((ROOT / "tests/scripts").glob("test_*.py"))]
        if any([run.wait() for run in runs]):
            return False
    if picked is None:
        return test_full(ws, tree)
    if picked and not test_all(ws, picked)[0]:
        return False
    record("changed", tree, f"{len(picked)} suites")
    return True


def post(body, session=None, timeout=TIMEOUT):
    headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
               "Authorization": "Bearer proxy-managed"}
    if session:
        headers["Mcp-Session-Id"] = session
    request = urllib.request.Request(GATEWAY, json.dumps(body).encode(), headers)
    with urllib.request.build_opener().open(request, timeout=timeout) as response:
        new_session = response.headers.get("Mcp-Session-Id")
        text = response.read().decode()
    messages = []
    # Not splitlines(): a test's name can have a U+2028 in it, which ends a line there.
    for line in text.split("\n"):
        if line.startswith("data:"):
            try:
                messages.append(json.loads(line[5:]))
            except ValueError:
                pass
    if not messages and text.strip():
        try:
            messages = [json.loads(text)]
        except ValueError:
            pass
    return new_session, messages


def connect():
    session, _ = post({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-06-18", "capabilities": {},
        "clientInfo": {"name": "sandshell-sandbox", "version": "1"}}})
    post({"jsonrpc": "2.0", "method": "notifications/initialized"}, session)
    # The gateway offers its own tools until a server is added to the session.
    post({"jsonrpc": "2.0", "id": 2, "method": "tools/call",
          "params": {"name": "mcp-add", "arguments": {"name": "xcode"}}}, session)
    SESSION_FILE.write_text(session)
    return session


def rpc(method, params):
    """One request; gateway sessions don't last, so a stale one is replaced."""
    body = {"jsonrpc": "2.0", "id": 7, "method": method, "params": params}
    session = SESSION_FILE.read_text().strip() if SESSION_FILE.exists() else connect()
    try:
        return post(body, session)[1]
    except urllib.error.HTTPError as error:
        if error.code not in (400, 404):
            raise
    return post(body, connect())[1]


def call(tool, arguments=None):
    """A tool's text, or "" for an empty response."""
    messages = rpc("tools/call", {"name": tool, "arguments": arguments or {}})
    if not messages:
        return ""
    result = messages[-1].get("result", messages[-1])
    content = result.get("content") if isinstance(result, dict) else None
    return "\n".join(item.get("text", "") for item in content) if content else json.dumps(messages[-1])


def workspace():
    for line in call("XcodeListWorkspaces").splitlines():
        if PROJECT in line and "workspaceIdentifier: " in line:
            return line.split("workspaceIdentifier: ")[1].split(",")[0]
    sys.exit(f"Xcode doesn't have {PROJECT} open.")


def issues(ws, severity="error", wait=False):
    """Print the build log's issues, once each; whether the build succeeded."""
    log = json.loads(call("GetBuildLog", {"workspaceIdentifier": ws, "severity": severity}))
    for _ in range(300):  # the gateway can end the call before the build does
        if not wait or not log.get("buildIsRunning"):
            break
        time.sleep(2)
        log = json.loads(call("GetBuildLog", {"workspaceIdentifier": ws, "severity": severity}))
    seen, recent = set(), {}
    for entry in log.get("buildLogEntries", []):
        for issue in entry.get("emittedIssues", []):
            key = (issue.get("path"), issue.get("line"), issue.get("message"))
            if key not in seen:
                seen.add(key)
                path = Path(issue.get("path") or "?")
                print(f"  {path.name}:{issue.get('line')}: {issue.get('message')}")
                if severity == "error" and path.exists() and time.time() - path.stat().st_mtime < 300:
                    recent[path.name] = int(time.time() - path.stat().st_mtime)
    if recent:
        print("Changed in the last 5 minutes (not by you? another session is mid-edit: try again shortly): "
              + ", ".join(f"{name} {age} s ago" for name, age in recent.items()))
    print(log.get("buildResult"))
    return "succeeded" in (log.get("buildResult") or "") and not log.get("buildIsRunning")


def build(ws):
    call("BuildProject", {"workspaceIdentifier": ws, "buildForTesting": True})
    return issues(ws, wait=True)


def run_tests(tool, arguments):
    """A test run's answer, once the one going on (the user's own, or one the
    gateway's minute ended early) is over."""
    told = False
    for _ in range(120):
        answer = call(tool, arguments)
        if "already running" not in answer:
            return answer
        if not told:
            say("Waiting for the tests Xcode is running now")
            told = True
        time.sleep(5)
    return answer


def test(ws, names):
    arguments = {"workspaceIdentifier": ws}
    tool = "RunAllTests"
    if names:
        tool = "RunSomeTests"
        arguments["tests"] = [{"targetName": TARGET, "testIdentifier": name} for name in names]
    run = {}
    for _ in range(2):  # the first run after a build can answer with nothing
        try:
            run = json.loads(run_tests(tool, arguments) or "{}")
        except ValueError:
            run = {}
        if run.get("summary"):
            break
    if not run.get("summary"):
        print(f"No test result: {json.dumps(run)[:400]}")
        return False
    print(run["summary"])
    for result in run.get("results", []):
        if result.get("state") not in ("Passed", "Skipped"):
            print(f"  {result.get('state')} {result.get('identifier')}: " + " | ".join(result.get("errorMessages") or [])[:400])
    counts = run.get("counts", {})
    return counts.get("failed", 1) == 0 and counts.get("passed", 0) > 0


def release(ws, version):
    """Ask for a release: the Publish scheme's build starts it, and that's all a build does."""
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        sys.exit(f"Not a version: {version}")
    now, known = snapshot(), passes()
    if not any(kind in known and not changed_files(known[kind]["tree"], now) for kind in ("full", "changed")):
        sys.exit("This code hasn't passed its tests: run `test --changed` (or `test`, before a big release).")
    say(full_pass_status())
    if '"Publish"' not in call("XcodeListSchemes", {"workspaceIdentifier": ws}):
        sys.exit("Xcode has no Publish scheme: run `xcodegen generate` on the Mac.")
    request = Path(__file__).resolve().parent.parent / ".release-request"
    request.write_text(version)
    try:
        call("XcodeSwitchScheme", {"workspaceIdentifier": ws, "schemeName": "Publish"})
        call("BuildProject", {"workspaceIdentifier": ws})
    finally:
        call("XcodeSwitchScheme", {"workspaceIdentifier": ws, "schemeName": "Sandshell"})
    if request.exists():
        request.unlink()
        sys.exit("The Publish build didn't pick the request up; nothing started.")
    print(f"Release {version} started: confirm it on the Mac. Progress: release.log")


def suite_has_tests(name, root):
    """Whether `name`'s body, up to the next top-level type, holds a test."""
    for file in root.rglob("*.swift"):
        text = file.read_text()
        match = re.search(rf"^(?:final class|struct|enum|class) {name}\b", text, re.M)
        if match:
            rest = text[match.end():]
            end = re.search(r"^(?:final class|struct|enum|class) \w+", rest, re.M)
            return "@Test" in (rest[:end.start()] if end else rest)
    return False


def suites():
    """Every top-level test suite: each batch has to finish inside the gateway's minute."""
    root = Path(__file__).resolve().parent.parent / "tests" / "SandshellTests"
    found = set()
    for file in root.rglob("*.swift"):
        found.update(re.findall(r"^(?:final class|struct|enum|class) (\w+)", file.read_text(), re.M))
    return sorted(name for name in found if name.endswith("Tests") or suite_has_tests(name, root))


SLOW = ("TranscriptReadableTests", "ChatTranscriptSettleTests")


def test_full(ws, tree):
    """Every test, and the record of it."""
    passed, summary = test_all(ws)
    if summary:
        record("full" if passed else "failed", tree, summary)
    return passed


def test_all(ws, names=None):
    names = names or suites()
    batches = [[name] for name in SLOW if name in names]
    rest = [name for name in names if name not in SLOW]
    batches += [rest[i:i + 20] for i in range(0, len(rest), 20)]  # 40 of them outgrew the gateway's minute
    passed = failed = skipped = done = 0
    while batches:
        batch, run, silent = batches.pop(0), {}, 0
        while batch and silent < (2 if len(batch) > 1 else 12):
            arguments = {"workspaceIdentifier": ws, "tests": [{"targetName": TARGET, "testIdentifier": n} for n in batch]}
            answer = run_tests("RunSomeTests", arguments)
            try:
                run = json.loads(answer or "{}")
            except ValueError:
                run = {}
            if run.get("counts"):
                break
            # A helper type that only looked like a suite.
            missing = re.search(r"Test '(\w+)' not found", answer or "")
            if missing and missing.group(1) in batch:
                batch.remove(missing.group(1))
            else:
                silent += 1  # (the first run after a build can answer with nothing)
        if not batch:
            continue
        counts = run.get("counts")
        if not counts and len(batch) > 1:  # more than the minute holds: each half, then
            half = len(batch) // 2
            batches[:0] = [batch[:half], batch[half:]]
            continue
        done += 1
        if not counts:
            print(f"No result for {batch[0]}: {json.dumps(run)[:300]}")
            return False, None
        passed += counts.get("passed", 0)
        failed += counts.get("failed", 0)
        skipped += counts.get("skipped", 0)
        for result in run.get("results", []):
            if result.get("state") not in ("Passed", "Skipped"):
                print(f"  {result.get('state')} {result.get('identifier')}: " + " | ".join(result.get("errorMessages") or [])[:400])
    summary = f"{passed + failed + skipped} tests in {done} batches: {passed} passed, {failed} failed, {skipped} skipped"
    print(summary)
    return failed == 0 and passed > 0, summary


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else "help"
    if command == "tools":
        for tool in rpc("tools/list", {})[-1]["result"]["tools"]:
            print(tool["name"])
    elif command == "call":
        tool, arguments = sys.argv[2], json.loads(sys.argv[3]) if len(sys.argv) > 3 else {}
        if tool == "RunProject":
            return 0 if run_app(workspace(), "a debug run") else 1
        if tool == "StopProject":
            return 0 if stop_app(workspace()) else 1
        if tool in ("RunSomeTests", "RunAllTests"):
            testing(workspace(), tool, lambda _: print(call(tool, arguments)), build_first=False)
        elif READ_ONLY.match(tool):
            print(call(tool, arguments))
        else:
            with Turn(tool):
                print(call(tool, arguments))
    elif command == "status":
        status()
    elif command in ("run", "stop"):
        flags = {a for a in sys.argv[2:] if a.startswith("--")}
        if flags - {"--wait", "--take"}:
            sys.exit(f"Unknown: {' '.join(sorted(flags - {'--wait', '--take'}))}")
        if command == "stop":
            return 0 if stop_app(workspace(), "--take" in flags) else 1
        why = " ".join(a for a in sys.argv[2:] if not a.startswith("--"))
        if not why:
            sys.exit('Say what it\'s for: run "checking the rebuild question"')
        return 0 if run_app(workspace(), why, "--wait" in flags, "--take" in flags) else 1
    elif command == "log":
        issues(workspace(), sys.argv[2] if len(sys.argv) > 2 else "error")
    elif command == "build":
        with Turn("building"):
            return 0 if build(workspace()) else 1
    elif command == "release":
        # (A build while Xcode is on the Publish scheme would be a release's.)
        with Turn("starting a release"):
            release(workspace(), sys.argv[2] if len(sys.argv) > 2 else "")
    elif command == "test":
        names = sys.argv[2:]
        if names == ["--changed", "--list"]:
            return 0 if test_changed(None, snapshot(), only_list=True) else 1
        if names == ["--if-due"] and not full_pass_due():
            say(full_pass_status())
            return 0
        if any(n.startswith("--") for n in names) and names not in (["--changed"], ["--if-due"]):
            sys.exit(f"Unknown: {' '.join(names)}")
        if names == ["--changed"]:
            doing, work = "testing what changed", test_changed
        elif names == ["--if-due"]:  # another session may have run it while this one waited
            doing, work = "running every test", lambda ws, tree: not full_pass_due() or test_full(ws, tree)
        elif names:
            doing = f"testing {', '.join(names[:3])}{'…' if len(names) > 3 else ''}"
            work = lambda ws, _: test(ws, names)
        else:
            doing, work = "running every test", test_full
        ws = workspace()
        passed = testing(ws, doing, lambda tree: work(ws, tree))
        if passed and full_pass_due():
            say(full_pass_status() + ", in the background once nothing waits on you.")
        return 0 if passed else 1
    else:
        print(__doc__)
    return 0


if __name__ == "__main__":
    sys.exit(main())
