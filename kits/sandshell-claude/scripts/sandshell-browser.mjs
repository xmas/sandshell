// sandshell-browser: a web browser beside the chat, on the Mac running
// Sandshell, for an agent in a sandbox to drive.
//
//   sandshell-browser help
//
// This knows none of the commands: it leaves its arguments in the workspace's
// .sandshell/browser (mounted from the Mac), where Sandshell runs them and
// writes the answer beside them. So the commands are always the running app's.
import fs from "node:fs";
import path from "node:path";
import { randomUUID } from "node:crypto";

const quit = (text, code = 1) => { process.stderr.write(text + "\n"); process.exit(code); };
// Beside the notes folder the launch names.
const dir = process.env.SANDSHELL_BROWSER_DIR
  ?? (process.env.SANDSHELL_NOTIFY_DIR && path.join(path.resolve(process.env.SANDSHELL_NOTIFY_DIR), "..", "browser"));
if (!dir) quit("sandshell-browser: this isn't a session Sandshell launched (no SANDSHELL_NOTIFY_DIR)");

const id = randomUUID();
const request = path.join(dir, `${id}.request`), reply = path.join(dir, `${id}.reply`), temporary = path.join(dir, `.${id}.tmp`);
const session = process.env.SANDSHELL_SESSION;
const clean = () => { for (const file of [temporary, request]) fs.rmSync(file, { force: true }); };
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => { clean(); process.exit(130); });

try {
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(temporary, JSON.stringify({ id, session: /^[0-9a-f-]{36}$/i.test(session ?? "") ? session : null, args: process.argv.slice(2) }));
  fs.renameSync(temporary, request);
} catch (e) {
  quit(`sandshell-browser: couldn't leave the command in ${dir}: ${e.message}`);
}

const sleep = ms => new Promise(done => setTimeout(done, ms));
const began = Date.now();
// Longer than the app waits for the user's yes (2 minutes) and then a slow page.
const limit = Number(process.env.SANDSHELL_BROWSER_TIMEOUT ?? 200) * 1000;
for (;;) {
  let text;
  try { text = fs.readFileSync(reply, "utf8"); } catch {}
  if (text !== undefined) {
    fs.rmSync(reply, { force: true });
    const answer = JSON.parse(text);
    const said = answer.text.replaceAll("{{dir}}", dir.replace(/\/$/, ""));
    (answer.ok ? process.stdout : process.stderr).write(said + "\n");
    process.exitCode = answer.ok ? 0 : 1;
    break;
  }
  const waited = Date.now() - began;
  // Sandshell takes a command at once; one still lying there has no reader.
  if (waited > 8000 && fs.existsSync(request)) {
    clean();
    quit("sandshell-browser: no answer. Sandshell has to be open on this folder, and new enough to have browsers.");
  }
  if (waited > limit) { clean(); quit("sandshell-browser: Sandshell took the command but didn't answer."); }
  await sleep(50);
}
