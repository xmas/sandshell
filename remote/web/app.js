// Sandshell Remote Control — the web client a phone, PC or another Mac loads
// from the Mac. One event stream (/api/events) brings the session list and,
// for the open chat, its state then patches; commands are POSTs.
"use strict";

const $ = (id) => document.getElementById(id);
// Inside Sandshell's own window (ChatWebView): the app hands this page the
// chat's events and takes its commands; no server, no pairing, no list.
const native = window.webkit?.messageHandlers?.sandshell;
if (native) document.documentElement.classList.add("embedded");
// The chat in Sandshell's own window (ChatWebTranscript): its transcript
// does what a window's does (Copy, Fork, file links, find). With the window's
// own composer and cards ("transcript-only"), this page is the conversation.
const inWindow = !!native && document.documentElement.classList.contains("in-window");
const transcriptOnly = document.documentElement.classList.contains("transcript-only");
// Replies, messages and code have Copy, in the window and on a device.
if (inWindow || !native) document.documentElement.classList.add("can-copy");
const el = {
  app: $("app"), listPane: $("list-pane"), chatPane: $("chat-pane"), checkPane: $("check-pane"), placeholder: $("placeholder"),
  host: $("host"), conn: $("conn"), theme: $("theme"), inbox: $("inbox"), sessions: $("sessions"), empty: $("empty"),
  back: $("back"), title: $("chat-title"), sub: $("chat-sub"),
  transcript: $("transcript"), cards: $("cards"), workingOn: $("working-on"), pillBox: $("pill-box"), composer: $("composer"), input: $("input"),
  send: $("send"), file: $("file"), attachments: $("attachments"), status: $("status"),
  completions: $("completions"), mirror: $("mirror"), useSuggestion: $("use-suggestion"),
  plus: $("plus"), place: $("place"), mode: $("mode"), modeTitle: $("mode-title"), chooser: $("chooser"), chooserTitle: $("chooser-title"), ring: $("ring"), ringText: $("ring-text"),
  checkBack: $("check-back"), checkRun: $("check-run"), checkResults: $("check-results"),
  pairPane: $("pair-pane"), pairForm: $("pair-form"), pairHost: $("pair-host"), pairCode: $("pair-code"),
  pairName: $("pair-name"), pairSubmit: $("pair-submit"), pairError: $("pair-error"),
};

const state = {
  sessions: [],
  current: null,          // session id the chat pane shows
  items: new Map(),       // id -> item
  order: [],              // item ids in order
  nodes: new Map(),       // id -> element
  status: null,
  omitted: 0,
  pending: [],            // images to attach: {name, mimeType, data, url}
  held: [],               // what the window attached, held on the Mac: {id, name, url}
  stream: null,
  rev: null,              // the revision shown (state and patches carry one)
  openGroups: new Set(),  // runs of tool calls opened (by their first call's id)
  openMessages: new Set(), // long messages of yours opened (More)
  openDetails: new Set(),  // tools and thinking opened: each update rebuilds the item, and they stay open
  resyncing: false,
  listeners: new Set(),   // (event, data) => void, for /check
  itemLimit: null,        // items the stream's states carry (null: the Mac's usual 300); Show Earlier raises it
  keepScroll: false,      // the next state is earlier messages: keep the place, not jump to the end
  outbox: [],             // messages sent, not in the items yet: {client, node, item, queued}
};

// ---------- Routing ----------

function route() {
  const path = location.pathname;
  const m = path.match(/^\/s\/([0-9A-Fa-f-]{36})$/);
  const check = path === "/check";
  const id = m ? m[1].toUpperCase() : null;
  el.chatPane.hidden = !id;
  el.checkPane.hidden = !check;
  el.listPane.hidden = !!(id || check);
  el.placeholder.hidden = !!(id || check);
  if (id !== state.current || !state.stream) open(id);
  if (check) runChecks();
  renderList();
  renderInbox();   // the open chat's questions are its own cards, not here
}

function go(path) {
  if (location.pathname !== path) history.pushState(null, "", path);
  route();
}

window.addEventListener("popstate", route);
el.back.addEventListener("click", () => go("/"));
el.checkBack.addEventListener("click", () => go("/"));

// ---------- The event stream ----------

// `keep`: leave what's shown until the state replaces it (a resync).
function open(id, keep = false) {
  if (state.stream) state.stream.close();
  if (id !== state.current) leaveDraft(id);
  state.current = id;
  if (!keep) { resetTranscript(); state.itemLimit = null; state.outbox = []; }
  if (native) {
    state.stream = { close() {} };
    setConn("on");
    native.postMessage({ name: "ready" });
    return;
  }
  const url = "/api/events" + (id ? "?session=" + encodeURIComponent(id) : "")
    + (id && state.itemLimit ? "&items=" + state.itemLimit : "");
  const stream = new EventSource(url);
  state.stream = stream;
  setConn("connecting");
  stream.onopen = () => setConn("on");
  stream.onerror = () => {
    const closed = stream.readyState === EventSource.CLOSED;
    setConn(closed ? "off" : "connecting");
    // Refused (unpaired, or revoked on the Mac): pair. Otherwise try again soon.
    if (closed && state.stream === stream) {
      checkPaired().then((ok) => {
        // Still this stream's turn when the wait's over (not a chat opened since).
        if (ok && state.stream === stream) setTimeout(() => { if (state.stream === stream) open(state.current); }, 3000);
      });
    }
  };
  for (const name of ["hello", "sessions", "state", "patch", "gone", "alert"]) {
    stream.addEventListener(name, (e) => {
      const data = JSON.parse(e.data);
      handle(name, data);
      for (const listen of state.listeners) listen(name, data);
    });
  }
}

// The app's events, as the stream's would arrive.
window.sandshellReceive = (name, data) => {
  handle(name, data);
  for (const listen of state.listeners) listen(name, data);
};

function setConn(how) {
  el.conn.className = "conn " + (how === "on" ? "on" : how === "off" ? "off" : "");
  el.conn.title = how === "on" ? "Connected" : how === "off" ? "Disconnected" : "Connecting…";
}

// A patch that doesn't follow on from what's shown, or one that didn't apply,
// would leave the page wrong from then on: ask for everything instead.
function handle(name, data) {
  try {
    receive(name, data);
  } catch (err) {
    console.error("Sandshell: couldn't apply the " + name, err);
    resync();
  }
}

function resync() {
  if (state.resyncing) return;
  state.resyncing = true;
  // Again within a moment (the state itself wouldn't apply): not in a tight loop.
  const soon = Date.now() - (state.lastResync || 0) < 2000;
  state.lastResync = Date.now();
  setTimeout(() => {
    if (native) native.postMessage({ name: "resync" });
    else open(state.current, true);   // a new stream starts with the state
  }, soon ? 1000 : 0);
}

function receive(name, data) {
  switch (name) {
    case "hello":
      el.host.textContent = data.host;
      document.title = "Sandshell — " + data.host;
      setSessions(data.sessions);
      break;
    case "sessions":
      setSessions(data);
      break;
    case "state": {
      if (data.session.id !== state.current) return;
      // Where the reader is, from the end, before it's replaced (Show Earlier keeps it).
      const fromEnd = el.transcript.scrollHeight - el.transcript.scrollTop;
      resetTranscript();
      state.rev = data.rev ?? null;
      state.resyncing = false;
      state.omitted = data.omitted;
      for (const item of data.items) { state.items.set(item.id, item); state.order.push(item.id); }
      state.status = data.status;
      state.summary = data.session;
      if (state.keepScroll) {
        // Earlier messages above: what was on screen stays where it was.
        state.keepScroll = false;
        renderAll(false);
        el.transcript.scrollTop = el.transcript.scrollHeight - fromEnd;
      } else {
        renderAll(true);
      }
      takeDraft();
      sendWaiting();
      break;
    }
    case "patch":
      if (data.session !== state.current) return;
      if (state.resyncing) return;   // the state on its way covers it
      if (data.base != null && state.rev != null && data.base !== state.rev) { resync(); return; }
      // Patches with nothing under them (no state yet) would show fragments.
      if (data.base != null && state.rev == null) { resync(); return; }
      if (applyPatch(data) === false) return;
      if (data.rev != null) state.rev = data.rev;
      takeDraft();
      sendWaiting();
      break;
    case "alert":
      showAlert(data);
      break;
    case "config":
      configure(data);
      break;
    case "held":
      state.held = data;
      renderAttachments();
      renderStatus();
      break;
    case "gone":
      if (data.session === state.current) {
        state.resyncing = false;   // no state is coming: the next patch may ask again
        state.status = { ...(state.status || {}), phase: "closed", closedReason: "Remote Control is off for this chat on the Mac, or it closed." };
        renderStatus();
      }
      break;
  }
}

// An agent's note (sandshell-notify): a banner, tapped to open its chat; a
// system notification too where the browser allows one and the page is hidden.
function showAlert(a) {
  if (native) return;   // the Mac shows its own
  const name = state.sessions.find((s) => s.id === a.session)?.name;
  if (document.hidden && "Notification" in window && Notification.permission === "granted") {
    const n = new Notification(a.title, { body: a.message, tag: "note-" + a.session });
    n.onclick = () => { window.focus(); go("/s/" + a.session); n.close(); };
  }
  navigator.vibrate?.(120);
  const b = document.createElement("button");
  b.className = "alert";
  b.type = "button";
  const t = document.createElement("strong");
  t.textContent = a.title;
  const m = document.createElement("span");
  m.textContent = a.message;
  b.append(t, m);
  if (name && name !== a.title) { const s = document.createElement("small"); s.textContent = name; b.append(s); }
  b.addEventListener("click", () => { b.remove(); go("/s/" + a.session); });
  document.body.append(b);
  setTimeout(() => b.remove(), 12000);
}

function setSessions(list) {
  state.sessions = list;
  renderList();
  renderInbox();
  const s = list.find((x) => x.id === state.current);
  if (s) { el.title.textContent = s.name; el.sub.textContent = s.agentName + " · " + s.folder; }
}

// ---------- Session list ----------

// The Mac's colors for a chat's folder (its sidebar's), for how this page is shown.
function folderShades(s) { return s?.color?.[pageTheme.dark ? "dark" : "light"]; }

// The list wears the open chat's folder color, as the window's sidebar does,
// and Send is filled with it. With none open: the folder's all the chats
// share, if they do. (In the window the Mac sends Send's color: `configure`.)
function wearFolderColor() {
  if (native) return;
  const open = state.sessions.find((s) => s.id === state.current);
  const grounds = new Set(state.sessions.map((s) => folderShades(s)?.ground));
  const c = folderShades(open || (grounds.size === 1 ? state.sessions[0] : null));
  el.listPane.classList.toggle("tinted", !!c);
  for (const [name, value] of Object.entries({
    "--folder-ground": c?.ground, "--folder-ink": c?.ink, "--folder-dim": c?.dim,
    "--send-accent-fill": c?.sendFill, "--send-accent-ink": c?.sendInk,
  })) {
    if (value) document.documentElement.style.setProperty(name, value);
    else document.documentElement.style.removeProperty(name);
  }
}

// The sun or moon over the list: the other of light and dark (index.html).
function showTheme() {
  const label = pageTheme.dark ? "Use light mode" : "Use dark mode";
  el.theme.classList.toggle("dark", pageTheme.dark);
  el.theme.title = label;
  el.theme.setAttribute("aria-label", label);
}
el.theme.addEventListener("click", () => pageTheme.toggle());
addEventListener("themechange", () => { showTheme(); renderList(); });
showTheme();

function renderList() {
  wearFolderColor();
  el.sessions.replaceChildren(...state.sessions.map((s) => {
    const li = document.createElement("li");
    const a = document.createElement("a");
    a.href = "/s/" + s.id;
    if (s.id === state.current) a.className = "current";
    a.addEventListener("click", (e) => { e.preventDefault(); go("/s/" + s.id); });
    const tile = span("tile", "");
    tile.setAttribute("aria-hidden", "true");
    const color = folderShades(s)?.tile;
    if (color) tile.style.background = color; else tile.hidden = true;
    const name = span("name", "");
    name.append(tile, s.name);
    a.append(
      name,
      span("badge " + s.phase, phaseLabel(s.phase)),
      span("meta", s.agentName + " · " + s.folder));
    if (s.waiting) a.append(span("waiting", "Waiting for you: " + s.waiting));
    li.append(a);
    return li;
  }));
  el.empty.hidden = state.sessions.length > 0;
}

// Needs You: every other chat's permission and question, answered here
// without opening it (the open chat's are in its own cards).
function renderInbox() {
  if (!el.inbox) return;
  const asking = state.sessions.filter((s) => s.id !== state.current && (s.permission || s.question));
  // Keep a card someone is typing in.
  const key = JSON.stringify(asking.map((s) => [s.id, s.permission?.id, s.question?.id]));
  if (el.inbox.dataset.key === key) return;
  el.inbox.dataset.key = key;
  el.inbox.hidden = !asking.length;
  if (!asking.length) { el.inbox.replaceChildren(); return; }
  const h = document.createElement("h2");
  h.textContent = "Needs You";
  el.inbox.replaceChildren(h, ...asking.map((s) => {
    const wrap = document.createElement("section");
    wrap.className = "asking";
    const a = document.createElement("a");
    a.href = "/s/" + s.id;
    a.className = "from";
    a.textContent = s.name;
    a.addEventListener("click", (e) => { e.preventDefault(); go("/s/" + s.id); });
    wrap.append(a);
    if (s.permission) wrap.append(permissionCard(s.permission, s.id));
    if (s.question) wrap.append(questionCard(s.question, s.id));
    return wrap;
  }));
}

function phaseLabel(phase) {
  return { starting: "Starting", ready: "Ready", running: "Working", closed: "Closed" }[phase] || phase;
}

function span(cls, text) {
  const s = document.createElement("span");
  s.className = cls;
  s.textContent = text;
  return s;
}

// ---------- Transcript ----------

function resetTranscript() {
  state.rev = null;
  state.items = new Map();
  state.order = [];
  state.nodes = new Map();
  state.status = null;
  state.omitted = 0;
  itemSizes.disconnect();
  el.transcript.replaceChildren();
  el.cards.replaceChildren();
  renderStatus();
}

function applyPatch(p) {
  // Text added to items the page has: one it doesn't have means it's lost its place.
  if ((p.appends || []).some((a) => !state.items.has(a.id))) { resync(); return false; }
  const stick = pinned || nearBottom();
  for (const a of p.appends || []) {
    const item = { ...state.items.get(a.id) };
    item.text = (item.text || "") + a.text;
    state.items.set(a.id, item);
    const old = state.nodes.get(a.id);
    const node = renderItem(item);
    state.nodes.set(a.id, node);
    if (old) { itemSizes.unobserve(old); old.replaceWith(node); }
  }
  for (const item of p.upserts) {
    if (!state.items.has(item.id) && !p.order) state.order.push(item.id);
    state.items.set(item.id, item);
    const old = state.nodes.get(item.id);
    const node = renderItem(item);
    state.nodes.set(item.id, node);
    if (old) { itemSizes.unobserve(old); old.replaceWith(node); }
  }
  if (p.order) {
    state.order = p.order;
    const keep = new Set(p.order);
    for (const id of [...state.items.keys()]) if (!keep.has(id)) { state.items.delete(id); const gone = state.nodes.get(id); if (gone) { itemSizes.unobserve(gone); gone.remove(); } state.nodes.delete(id); settledReplies.delete(id); }
  }
  // Put every node in order (cheap: only moves what's out of place). A turn's
  // artboard strip, after its last item, is stepped over, not displaced: the
  // next item went in before it, the strip was moved back, and moving it
  // reloaded its pages on every patch.
  let prev = el.transcript.querySelector(".omitted");
  for (const id of state.order) {
    let node = state.nodes.get(id);
    if (!node) { const item = state.items.get(id); if (!item) continue; node = renderItem(item); state.nodes.set(id, node); }
    let want = prev ? prev.nextSibling : el.transcript.firstChild;
    // The runs' lines aren't items: stepped over here, put right by groupTools.
    while (want?.classList?.contains("artboard-strip") || want?.classList?.contains("tool-group")) want = want.nextSibling;
    if (node !== want) el.transcript.insertBefore(node, want);
    prev = node;
  }
  if (p.status) state.status = p.status;
  settleOutbox();
  groupTools();
  artboardStrips();
  renderCards();
  renderStatus();
  if (stick) scrollToBottom();
}

function renderAll(scroll) {
  settledReplies.clear();
  itemSizes.disconnect();
  const nodes = [];
  if (state.omitted > 0) {
    const o = document.createElement("div");
    o.className = "item omitted";
    if (inWindow) {
      // The Mac starts a long chat at its latest; the rest when asked.
      const more = document.createElement("button");
      more.type = "button";
      more.className = "show-earlier";
      more.textContent = "Show " + state.omitted + " Earlier Message" + (state.omitted === 1 ? "" : "s");
      more.addEventListener("click", () => { more.disabled = true; native.postMessage({ name: "showEarlier" }); });
      o.append(more);
    } else if (!native) {
      // The Mac sent the latest ones: this many more each time.
      const more = document.createElement("button");
      more.type = "button";
      more.className = "show-earlier";
      const n = Math.min(state.omitted, earlierPage);
      more.textContent = "Show " + n + " Earlier Message" + (n === 1 ? "" : "s");
      more.addEventListener("click", () => {
        more.disabled = true;
        state.itemLimit = state.items.size + earlierPage;
        state.keepScroll = true;
        open(state.current, true);   // a new stream starts with the longer state
      });
      o.append(more);
    } else {
      o.textContent = state.omitted + " earlier messages aren’t shown here.";
    }
    nodes.push(o);
  }
  for (const id of state.order) {
    const node = renderItem(state.items.get(id));
    state.nodes.set(id, node);
    nodes.push(node);
  }
  settleOutbox();
  el.transcript.replaceChildren(...nodes, ...state.outbox.map((m) => m.node));
  groupTools();
  artboardStrips();
  renderCards();
  renderStatus();
  if (scroll) scrollToBottom();
}

// How many earlier messages Show Earlier adds (the Mac's first state has 300).
const earlierPage = 300;

// ---------- Your messages, until the Mac has them ----------

// A message shows as soon as it's sent, dimmed, and gives way to the item
// the Mac made of it (its send's answer names it) when that arrives; one
// queued behind the turn gives way to the list over the composer (`queueList`).
function sendingNode(text, images, client) {
  const node = buildItem({ id: "sending-" + client, kind: "user", text,
    attachments: images.length ? images.map((i) => i.name) : undefined,
    thumbs: images.length ? images.map((i) => i.url) : undefined });
  node.classList.add("sending");
  node.removeAttribute("data-id");   // not an item: Copy, Fork and the runs step over it
  return node;
}

function settleOutbox() {
  for (let i = state.outbox.length - 1; i >= 0; i--) {
    const m = state.outbox[i];
    // Queued, it's in the list over the composer (its send's answer usually
    // comes before the patch that lists it), or gone already.
    const done = m.item ? state.items.has(m.item) : m.queued && (state.status?.queue?.length || Date.now() - m.at > 5000);
    if (done) { m.node.remove(); state.outbox.splice(i, 1); }
  }
}

// Each item's size, to keep the end in view as items grow (`pinned`, below).
const itemSizes = new ResizeObserver(() => keepAtEnd());

function nearBottom() {
  const t = el.transcript;
  return t.scrollHeight - t.scrollTop - t.clientHeight < 120;
}

function scrollToBottom() {
  requestAnimationFrame(() => { el.transcript.scrollTop = el.transcript.scrollHeight; });
}

function renderItem(item) {
  const div = buildItem(item);
  if (inWindow) decorate(item, div);
  else if (!native) addCopy(item, div);
  if (div.querySelector(".bubble.folded")) requestAnimationFrame(() => unfoldIfShort(div));
  itemSizes.observe(div);
  return div;
}

// Folded past this many lines (`.folded .said` in style.css).
const foldLines = 6;

// Whether a message of yours may run past `foldLines`: generously (a narrow
// phone wraps sooner); one that turns out to fit is unfolded once drawn.
function mayFold(text) {
  if (!text) return false;
  let lines = 0;
  for (const line of text.split("\n")) lines += Math.max(1, Math.ceil(line.length / 40));
  return lines > foldLines;
}

function unfoldIfShort(div) {
  const bubble = div.querySelector(".bubble.folded");
  const said = bubble?.querySelector(".said");
  if (!said || !div.isConnected) return;
  if (said.scrollHeight <= said.clientHeight + 1) {
    bubble.classList.remove("folded");
    bubble.querySelector(".more")?.remove();
  }
}

function buildItem(item) {
  const div = document.createElement("div");
  div.className = "item " + item.kind;
  div.dataset.id = item.id;
  switch (item.kind) {
    case "user": {
      const bubble = document.createElement("div");
      bubble.className = "bubble";
      const said = document.createElement("div");
      said.className = "said";
      said.textContent = item.text || "";
      bubble.append(said);
      // A long message shows its first lines, More for the rest.
      if (mayFold(item.text)) {
        const open = state.openMessages.has(item.id);
        bubble.classList.toggle("folded", !open);
        bubble.append(actionButton("more", open ? "Less" : "More", open ? "Show Less" : "Show All of It"));
      }
      if (item.attachments?.length) {
        const chips = document.createElement("div");
        chips.className = "chips";
        item.attachments.forEach((a, i) => {
          const chip = span("chip", "📎 " + a);
          const src = item.thumbs?.[i];
          if (!src) { chips.append(chip); return; }
          // An image sent with it: a small picture of it (its name, if the
          // picture's gone — a conversation reopened keeps only names).
          const img = document.createElement("img");
          img.className = "thumb";
          img.alt = a;
          img.title = a;
          img.loading = "lazy";
          img.src = src;
          img.addEventListener("error", () => img.replaceWith(chip), { once: true });
          chips.append(img);
        });
        bubble.append(chips);
      }
      div.append(bubble);
      break;
    }
    case "text":
      div.innerHTML = replyHTML(item);
      break;
    case "thought": {
      const d = document.createElement("details");
      const s = document.createElement("summary");
      s.textContent = "Thinking";
      const body = document.createElement("div");
      body.className = "body";
      body.textContent = item.text || "";
      d.append(s, body);
      keepOpen(d, item.id);
      div.append(d);
      break;
    }
    case "tool":
      div.append(renderTool(item));
      if (item.tool) div.classList.add(item.tool.status);
      break;
    case "plan": {
      const box = document.createElement("div");
      box.className = "plan";
      const h = document.createElement("h4");
      h.textContent = "Plan";
      const ul = document.createElement("ul");
      for (const e of item.plan || []) {
        const li = document.createElement("li");
        li.className = e.status;
        li.textContent = e.content;
        ul.append(li);
      }
      box.append(h, ul);
      const plan = item.plan || [];
      box.setAttribute("aria-label", "Plan: " + plan.filter((e) => e.status === "completed").length + " of " + plan.length + " done");
      div.append(box);
      break;
    }
    case "notice": {
      // Read like the agent's text, from the left, but narrower: an answered
      // question's lines ("• Release: Wait"), a stop, a switch that failed.
      const p = document.createElement("p");
      p.textContent = item.text || "";
      div.append(p);
      if (item.isError) div.classList.add("error");
      break;
    }
    case "image": {
      const img = document.createElement("img");
      img.loading = "lazy";
      img.alt = "Image from the agent";
      img.src = item.image;
      div.append(img);
      break;
    }
    case "changes":
      div.textContent = (item.restored ? "Restored " : "Changed ") + (item.paths || []).length + " file"
        + ((item.paths || []).length === 1 ? "" : "s") + ": " + (item.paths || []).map(basename).join(", ");
      break;
  }
  return div;
}

function renderTool(item) {
  const t = item.tool || { title: "Tool", status: "", input: "", output: "", diffs: [], images: [] };
  const d = document.createElement("details");
  const s = document.createElement("summary");
  const dot = document.createElement("span");
  dot.className = "dot";
  const title = document.createElement("span");
  title.className = "title";
  title.innerHTML = inline(escapeHTML(t.title || t.kind || "Tool"));
  s.append(dot, title);
  d.append(s);
  // Built when opened: a long run of tools stays cheap.
  d.addEventListener("toggle", () => {
    if (!d.open || d.querySelector(".body")) return;
    const body = document.createElement("div");
    body.className = "body";
    if (t.input && t.input !== t.title) body.append(pre(t.input));
    for (const diff of t.diffs || []) {
      const p = document.createElement("div");
      p.className = "diff-path";
      p.textContent = diff.path;
      body.append(p, renderDiff(diff));
    }
    if (t.output) body.append(pre(t.output));
    for (const src of t.images || []) {
      const img = document.createElement("img");
      img.loading = "lazy";
      img.src = src;
      body.append(img);
    }
    d.append(body);
  }, { once: false });
  keepOpen(d, item.id);
  return d;
}

// A details someone opened stays open through the updates that rebuild its
// item (a running tool, streaming thinking) — they used to snap shut.
function keepOpen(d, id) {
  if (state.openDetails.has(id)) d.open = true;
  d.addEventListener("toggle", () => {
    if (d.open) state.openDetails.add(id); else state.openDetails.delete(id);
  });
}

function renderDiff(diff) {
  const oldLines = diff.oldText ? diff.oldText.replace(/\n$/, "").split("\n") : [];
  const newLines = diff.newText.replace(/\n$/, "").split("\n");
  const p = document.createElement("pre");
  p.className = "diff";
  for (const [op, line] of lineDiff(oldLines, newLines)) {
    p.append(diffLine(op === "-" ? "del" : op === "+" ? "add" : "", op + " " + line));
  }
  return p;
}

// Lines kept, removed (-) and added (+), in order: a longest-common-subsequence
// diff, or (for a very big edit) everything old out and everything new in.
function lineDiff(a, b) {
  const n = a.length, m = b.length;
  if (n * m > 250000) return [...a.map((l) => ["-", l]), ...b.map((l) => ["+", l])];
  const dp = Array.from({ length: n + 1 }, () => new Uint32Array(m + 1));
  for (let i = n - 1; i >= 0; i--) {
    for (let j = m - 1; j >= 0; j--) dp[i][j] = a[i] === b[j] ? dp[i + 1][j + 1] + 1 : Math.max(dp[i + 1][j], dp[i][j + 1]);
  }
  const out = [];
  let i = 0, j = 0;
  while (i < n && j < m) {
    if (a[i] === b[j]) { out.push([" ", a[i]]); i++; j++; }
    else if (dp[i + 1][j] >= dp[i][j + 1]) out.push(["-", a[i++]]);
    else out.push(["+", b[j++]]);
  }
  while (i < n) out.push(["-", a[i++]]);
  while (j < m) out.push(["+", b[j++]]);
  return out;
}

function diffLine(cls, text) {
  const s = document.createElement("span");
  if (cls) s.className = cls;
  s.textContent = text + "\n";
  return s;
}

function pre(text) {
  const p = document.createElement("pre");
  p.textContent = text;
  return p;
}

function basename(path) { return path.split("/").pop(); }

// ---------- Markdown (escaped first, then a small safe subset) ----------

function escapeHTML(s) {
  return s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;").replace(/'/g, "&#39;");
}

function inline(s) {
  // `code` first, so nothing inside it is formatted.
  const codes = [];
  s = s.replace(/`([^`\n]+)`/g, (_, c) => { codes.push(c); return "\u0000" + (codes.length - 1) + "\u0000"; });
  s = s.replace(/\[([^\]\n]+)\]\(([^)\s]+)\)/g, (m, text, url) => {
    const href = url.replace(/&amp;/g, "&");
    // Something the agent put on a canvas (canvas://<board>/<page, design or
    // screen>): opens it beside the chat. Only the Mac can show a canvas.
    const canvas = href.match(/^canvas:\/\/([A-Za-z0-9][\w.-]*)\/([A-Za-z0-9][\w.~-]*)$/);
    if (canvas) {
      return inWindow
        ? `<a href="#" class="canvas-link" data-board="${canvas[1]}" data-id="${canvas[2]}" title="Show on the canvas">${text}</a>`
        : `<span class="canvas-link">${text}</span>`;
    }
    return /^(https?:|mailto:)/i.test(href) ? `<a href="${url}" target="_blank" rel="noopener noreferrer">${text}</a>` : m;
  });
  s = s.replace(/(^|[\s(])(https?:\/\/[^\s<)]+)/g, (_, pre, url) => `${pre}<a href="${url}" target="_blank" rel="noopener noreferrer">${url}</a>`);
  s = s.replace(/\*\*([^*\n]+)\*\*/g, "<strong>$1</strong>");
  s = s.replace(/(^|[^*\w])\*([^*\n]+)\*(?!\w)/g, "$1<em>$2</em>");
  s = s.replace(/(^|[^_\w])_([^_\n]+)_(?!\w)/g, "$1<em>$2</em>");
  s = s.replace(/~~([^~\n]+)~~/g, "<del>$1</del>");
  return s.replace(/\u0000(\d+)\u0000/g, (_, i) => "<code>" + codes[+i] + "</code>");
}

// A streaming reply grows by a few words every update: its blocks up to the
// last blank line outside a code fence are settled (a blank line ends every
// block here), so they're rendered once and kept; only the rest is rendered
// again. The whole reply was, every 80 ms, for as long as it ran.
const settledReplies = new Map();   // item id → { text, html }

function replyHTML(item) {
  const text = item.text || "";
  let settled = settledReplies.get(item.id);
  if (!settled || !text.startsWith(settled.text)) settled = { text: "", html: "" };
  const cut = settledEnd(text, settled.text.length);
  if (cut > settled.text.length) {
    settled = { text: text.slice(0, cut), html: settled.html + markdown(text.slice(settled.text.length, cut)) };
    settledReplies.set(item.id, settled);
  }
  return settled.html + markdown(text.slice(settled.text.length));
}

// Where the text's settled blocks end, looking from `from` (a line start
// outside a fence): just after its last blank line outside a fence.
function settledEnd(text, from) {
  let cut = from, inFence = false, at = from;
  while (at < text.length) {
    const nl = text.indexOf("\n", at);
    if (nl < 0) break;   // the last line isn't finished
    const line = text.slice(at, nl);
    if (/^```/.test(line)) inFence = !inFence;
    else if (!inFence && !line.trim() && at > from) cut = nl + 1;
    at = nl + 1;
  }
  return cut;
}

function markdown(src) {
  const out = [];
  const parts = src.split(/^```[^\n]*\n?/m);
  // Odd parts are inside a fence (an unclosed one runs to the end).
  parts.forEach((part, i) => {
    if (i % 2 === 1) { out.push("<pre><code>" + escapeHTML(part.replace(/\n$/, "")) + "</code></pre>"); return; }
    out.push(blocks(escapeHTML(part)));
  });
  return out.join("");
}

// A table's delimiter row: | --- | :--: | ---: | (outer pipes optional).
const delimiterRow = /^\s*\|?\s*:?-{1,}:?\s*(\|\s*:?-{1,}:?\s*)*\|?\s*$/;

// A row's cells: split on pipes that aren't escaped, without the outer ones.
function cells(row) {
  let r = row.trim();
  if (r.startsWith("|")) r = r.slice(1);
  if (r.endsWith("|") && !r.endsWith("\\|")) r = r.slice(0, -1);
  return r.split(/(?<!\\)\|/).map((c) => c.trim().replace(/\\\|/g, "|"));
}

// A table starts at a row with a pipe whose next line is a delimiter row
// (so a header streamed in alone stays text until its delimiter arrives).
function tableAt(lines, i) {
  const head = lines[i], next = lines[i + 1];
  if (next === undefined || !head.includes("|") || !delimiterRow.test(next) || !next.includes("-")) return null;
  const header = cells(head);
  if (header.length < 2 && !head.trim().startsWith("|")) return null;
  const align = cells(next).map((c) => c.startsWith(":") && c.endsWith(":") ? "center" : c.endsWith(":") ? "right" : "");
  const rows = [];
  let j = i + 2;
  while (j < lines.length && lines[j].trim() && lines[j].includes("|") && !delimiterRow.test(lines[j])) rows.push(cells(lines[j++]));
  const cell = (tag, text, k) => `<${tag}${align[k] ? ` style="text-align:${align[k]}"` : ""}>` + inline(text).replace(/&lt;br\s*\/?&gt;/gi, "<br>") + `</${tag}>`;
  const html = '<div class="table-wrap"><table><thead><tr>' + header.map((h, k) => cell("th", h, k)).join("") + "</tr></thead><tbody>"
    + rows.map((r) => "<tr>" + header.map((_, k) => cell("td", r[k] ?? "", k)).join("") + "</tr>").join("") + "</tbody></table></div>";
  return { html, end: j };
}

function blocks(text) {
  const lines = text.split("\n");
  const html = [];
  let para = [], list = null, quote = [];
  const flushPara = () => { if (para.length) { html.push("<p>" + inline(para.join("<br>")) + "</p>"); para = []; } };
  const flushList = () => { if (list) { html.push(`<${list.tag}>` + list.items.map((x) => "<li>" + inline(x) + "</li>").join("") + `</${list.tag}>`); list = null; } };
  // A quote holds blocks of its own (a table, a list).
  const flushQuote = () => { if (quote.length) { html.push("<blockquote>" + blocks(quote.join("\n")) + "</blockquote>"); quote = []; } };
  const flushAll = () => { flushPara(); flushList(); flushQuote(); };
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    let m;
    if ((m = line.match(/^&gt;\s?(.*)$/))) { flushPara(); flushList(); quote.push(m[1]); continue; }
    flushQuote();
    if (!line.trim()) { flushAll(); continue; }
    const table = tableAt(lines, i);
    if (table) { flushAll(); html.push(table.html); i = table.end - 1; continue; }
    if ((m = line.match(/^(#{1,6})\s+(.*)$/))) { flushAll(); const n = Math.min(m[1].length + 1, 4); html.push(`<h${n}>` + inline(m[2]) + `</h${n}>`); continue; }
    if ((m = line.match(/^\s*[-*+]\s+(.*)$/))) { flushPara(); if (!list || list.tag !== "ul") { flushList(); list = { tag: "ul", items: [] }; } list.items.push(m[1]); continue; }
    if ((m = line.match(/^\s*\d+[.)]\s+(.*)$/))) { flushPara(); if (!list || list.tag !== "ol") { flushList(); list = { tag: "ol", items: [] }; } list.items.push(m[1]); continue; }
    if (/^\s*([-*_])\s*\1\s*\1[\s\1]*$/.test(line)) { flushAll(); html.push("<hr>"); continue; }
    if (list) { list.items[list.items.length - 1] += " " + line.trim(); continue; }
    para.push(line);
  }
  flushAll();
  return html.join("");
}

// ---------- Cards: permission and question ----------

// A URL's host, or the URL: one Foundation took but the page's URL won't
// ("http://") threw, and every state after it.
function urlHost(url) {
  try { return new URL(url).host || url; } catch { return url; }
}

// The cards over the composer: what waits on you (the agent's question or
// permission, a browser, a host its sandbox can't reach, a refused sign-in),
// a slow start, the turn's plan and the messages waiting for it to end. A
// card stays the same element until what it's about changes, so one being
// filled in keeps what's typed (and the keyboard).
function renderCards() {
  if (transcriptOnly) return;   // the window's own ask
  const s = state.status || {};
  const cards = [
    s.question && ["question", s.question.id, () => questionCard(s.question)],
    s.permission && ["permission", s.permission.id, () => permissionCard(s.permission)],
    s.browser && ["browser", s.browser, () => browserCard(s.browser)],
    s.network && ["network", s.network, () => networkCard(s.network)],
    s.signIn && ["sign-in", s.signIn, () => signInCard(s.signIn)],
    s.start && ["start", s.start, () => startCard(s.start)],
    showsPlan(s.plan) && ["plan", s.plan, () => planPin(s.plan)],
    s.queue?.length && ["queue", s.queue, () => queueList(s.queue)],
  ].filter(Boolean);
  const focused = el.cards.contains(document.activeElement)
    ? document.activeElement.closest("[data-card]")?.dataset.card : null;
  const old = new Map([...el.cards.children].map((node) => [node.dataset.key, node]));
  let asked = false;
  const nodes = cards.map(([kind, about, make]) => {
    const key = JSON.stringify([state.current, kind, about]);
    const kept = old.get(key);
    if (kept) { old.delete(key); return kept; }
    const node = make();
    node.dataset.card = kind;
    node.dataset.key = key;
    asked ||= kind === "question";
    return node;
  });
  for (const gone of old.values()) gone.remove();
  nodes.forEach((node, i) => { if (el.cards.children[i] !== node) el.cards.insertBefore(node, el.cards.children[i] || null); });
  const list = el.cards.querySelector(".start-steps");
  if (list) list.scrollTop = list.scrollHeight;
  if (asked) focusQuestion();
  // The card the keyboard was in went: to the one in its place, else the message box.
  else if (focused && !el.cards.contains(document.activeElement)) {
    const next = el.cards.querySelector(`[data-card="${focused}"]`);
    if (next) (next.matches("form") ? next : next.querySelector("button"))?.focus();
    else if (!touch) el.input.focus();
  }
}

// The agent's question takes the keyboard (1–9, Return, Esc), as in the
// window — not from a message being typed, nor on a phone.
function focusQuestion() {
  const card = el.cards.querySelector('[data-card="question"]');
  const at = document.activeElement;
  if (!card || touch || !document.hasFocus() || card.contains(at)) return;
  if (at === el.input ? !el.input.value : at === document.body || el.cards.contains(at)) card.focus();
}
addEventListener("focus", focusQuestion);   // asked while you were elsewhere

// ⌘↩ allows once, wherever the keyboard is in the chat.
document.addEventListener("keydown", (e) => {
  if (e.key !== "Enter" || !(e.metaKey || e.ctrlKey) || (touch && el.input.value)) return;
  const allow = !el.chatPane.hidden && el.cards.querySelector('[data-card="permission"] .primary');
  if (!allow) return;
  e.preventDefault();
  e.stopPropagation();
  allow.click();
}, true);

function card(cls, title, detail) {
  const node = document.createElement(cls.includes("question") ? "form" : "div");
  node.className = "card " + cls;
  const h = document.createElement("h3");
  h.innerHTML = inline(escapeHTML(title));
  node.append(h);
  if (detail) {
    const p = document.createElement("p");
    p.className = "card-detail";
    p.textContent = detail;
    node.append(p);
  }
  return node;
}

function cardActions(...buttons) {
  const row = document.createElement("div");
  row.className = "card-actions";
  row.append(...buttons.filter(Boolean));
  return row;
}

function permissionCard(p, session = state.current) {
  const node = card("asks", p.title);
  node.append(cardActions(...p.options.map((o) => {
    const b = button(o.name, o.kind === "allow_once" ? "primary" : o.kind.startsWith("reject") ? "danger" : "",
      () => command("permission", { permission: p.id, option: o.id }, b, session));
    return b;
  })));
  return node;
}

function browserCard(ask) {
  const node = card("asks", ask.title, ask.detail);
  const mac = state.config?.canUseMac;
  if (!mac) node.append(note("Allow it from Sandshell on the Mac."));
  node.append(cardActions(button("Not Now", "", (e) => command("browser", { allow: false }, e.target)),
    mac && button("Allow Full Control", "primary", (e) => command("browser", { allow: true }, e.target))));
  return node;
}

function networkCard(ask) {
  const node = card("warns", ask.title, ask.detail);
  const mac = state.config?.canUseMac;
  // What's for every sandbox is the Mac's to answer.
  node.append(cardActions(...ask.answers.filter((a) => mac || !a.isEverywhere).map((a) =>
    button(a.title, a.id === "allow" ? "primary" : "", (e) => command("network", { request: ask.id, answer: a.id }, e.target))),
    mac && button("Network Requests…", "link", () => tellMac("showNetworkRequests"))));
  return node;
}

function signInCard(help) {
  const node = card("warns", help.title, help.detail);
  const mac = state.config?.canUseMac;
  if (help.offersSignIn && !mac) node.append(note("Sign in from this chat in Sandshell on the Mac."));
  node.append(cardActions(help.offersSignIn && mac && button("Sign In…", "primary", () => tellMac("signIn")),
    button("Send Again", "", async (e) => putBack(await command("sendAgain", {}, e.target)))));
  return node;
}

function startCard(start) {
  const node = card(start.failed ? "failed" : "quiet", start.title);
  const steps = document.createElement("ol");
  steps.className = "start-steps";
  for (const step of start.steps) {
    const li = document.createElement("li");
    if (step.isError) li.className = "error";
    li.append(span("at", step.at), span("what", step.text));
    if (step.detail) li.append(span("why", step.detail));
    steps.append(li);
  }
  node.append(steps, cardActions(
    button("Copy Details", "", async (e) => {
      e.target.textContent = await copyText(start.details) ? "Copied" : "Couldn’t copy";
    }),
    state.config?.canUseMac && button("Show Log", "", () => tellMac("showLog"))));
  return node;
}

// The Mac's clipboard in its window, else this device's (over plain http a
// browser only has the old way).
async function copyText(text) {
  if (native) { await native.postMessage({ name: "copy", text }); return true; }
  try { await navigator.clipboard.writeText(text); return true; } catch { /* the old way */ }
  const area = document.createElement("textarea");
  area.value = text;
  // Out of sight, without the phone's keyboard, or a zoom (under 16 px).
  area.readOnly = true;
  Object.assign(area.style, { position: "fixed", top: "0", opacity: "0", fontSize: "16px" });
  const back = document.activeElement;
  document.body.append(area);
  area.select();
  area.setSelectionRange(0, text.length);   // (iOS)
  const ok = document.execCommand("copy");
  area.remove();
  if (back && back !== document.body) back.focus({ preventScroll: true });
  return ok;
}

function note(text) {
  const p = document.createElement("p");
  p.className = "card-detail";
  p.textContent = text;
  return p;
}

// The running turn's plan: the step it's on, opening to all of them. A
// finished one stays a moment, then goes.
const plan = { open: false, done: null, timer: null };

function showsPlan(p) {
  if (!p) { plan.open = false; plan.done = null; clearTimeout(plan.timer); plan.timer = null; return false; }
  if (!p.isComplete) { plan.done = null; clearTimeout(plan.timer); plan.timer = null; return true; }
  plan.timer ||= setTimeout(() => { plan.done = true; plan.open = false; renderCards(); }, 2000);
  return !plan.done;
}

function planPin(p) {
  const node = document.createElement("div");
  node.className = "plan-pin";
  const line = document.createElement("button");
  line.type = "button";
  const list = document.createElement("ul");
  for (const e of p.entries) {
    const li = document.createElement("li");
    li.append(span("plan-mark " + e.status, ""), span("what", e.content));
    li.classList.toggle("completed", e.status === "completed");
    list.append(li);
  }
  const show = () => {
    list.hidden = !plan.open;
    line.setAttribute("aria-expanded", plan.open);
    line.setAttribute("aria-label", (plan.open ? "Hide the plan" : "Show the whole plan") + ", " + p.count + " done");
    line.replaceChildren(...(plan.open ? [span("what heading", "Plan")]
      : [span("plan-mark " + p.status, ""), span("what", p.headline)]), span("count", p.count), span("chevron", plan.open ? "⌄" : "⌃"));
    if (plan.open) list.querySelector(".in_progress")?.scrollIntoView({ block: "nearest" });
  };
  line.addEventListener("click", () => { plan.open = !plan.open; show(); });
  node.append(line, list);
  show();
  return node;
}

// The messages waiting for the turn, in the order they'll go.
function queueList(queue) {
  const list = document.createElement("ul");
  list.className = "queue";
  list.setAttribute("aria-label", "Queued messages");
  for (const m of queue) {
    const li = document.createElement("li");
    const text = span("what", [m.text.replace(/\s+/g, " "), ...m.files.map((f) => "📎 " + f)].filter(Boolean).join("  "));
    text.title = m.text;
    const edit = button("Edit", "", async (e) => putBack(await command("unqueue", { id: m.id, edit: true }, e.target)));
    edit.title = "Edit this message (it leaves the queue)";
    const remove = button("×", "", (e) => command("unqueue", { id: m.id }, e.target));
    remove.title = "Remove from queue";
    remove.setAttribute("aria-label", "Remove from queue");
    li.append(span("tag", "Queued"), text, edit, remove);
    list.append(li);
  }
  return list;
}

// A message handed back to edit: in the field, ahead of what's typed there.
function putBack(message) {
  if (!message || message.text == null) return;
  for (const path of message.files || []) typing.files.add(path);
  for (const { name, mimeType, data } of message.images || []) {
    state.pending.push({ name, mimeType, data, url: "data:" + mimeType + ";base64," + data });
  }
  const typed = walking() ? typing.walk.draft : el.input.value;
  typing.walk = null;
  setField([message.text, typed].filter(Boolean).join("\n\n"));
  renderAttachments();
  renderStatus();
  draftTyped();
  el.input.focus();
}

// What a question's field would answer with; undefined: nothing yet
// (AgentQuestionForm.value).
function fieldAnswer(field, value) {
  switch (field.kind) {
    case "choice": return value ?? undefined;
    case "multiChoice": return value?.length ? value : undefined;
    case "toggle": return !!value;
    case "number": {
      const n = typeof value === "number" ? value : value?.trim() ? Number(value) : NaN;
      const ok = Number.isFinite(n) && (!field.integer || (Number.isInteger(n) && Math.abs(n) < 2 ** 53));
      return ok ? n : undefined;
    }
    default: return typeof value === "string" && value.trim() ? value.trim() : undefined;
  }
}

// The agent's question (AgentQuestionView): choices with their details, the
// preview of the one picked or pointed at, an Other box per question.
// Return submits, Esc skips, 1–9 pick when there's one choice to make.
function questionCard(q, session = state.current) {
  const node = card("question", q.message);
  node.tabIndex = -1;
  node.setAttribute("aria-label", "Question from the agent: " + q.message);
  const answer = (action, content) => command("question", { question: q.id, action, content }, null, session);
  if (q.url) {
    const p = note(q.url);
    p.classList.add("address");
    node.append(p);
    if (state.config?.canUseMac) {
      node.append(cardActions(button("Not Now", "", () => answer("decline")),
        button("Open Link", "primary", () => answer("accept", {}))));   // the Mac opens it
    } else {
      const a = document.createElement("a");
      a.href = q.url; a.target = "_blank"; a.rel = "noopener noreferrer";
      a.textContent = "Open " + urlHost(q.url);
      node.append(a, note("Opens on this device. The agent waits until you say you’re done."),
        cardActions(button("Not Now", "", () => answer("decline")), button("Done", "primary", () => answer("accept", {}))));
    }
    node.addEventListener("submit", (e) => e.preventDefault());
    node.addEventListener("keydown", (e) => {
      if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); answer("decline"); }
    });
    return node;
  }

  const questions = q.fields.filter((f) => !f.companionOf);
  const companion = (f) => q.fields.find((c) => c.companionOf === f.id);
  const several = questions.length > 1;
  const values = {};
  for (const f of q.fields) {
    const v = fieldAnswer(f, f.defaultValue ?? undefined);
    const options = (f.options || []).map((o) => o.id);
    values[f.id] = f.kind === "multiChoice" ? options.filter((id) => Array.isArray(v) && v.includes(id))
      : f.kind === "choice" ? (options.includes(v) ? v : undefined) : v;
  }
  const answered = (f) => fieldAnswer(f, values[f.id]) !== undefined;
  const ready = () => q.fields.every((f) => !f.required || answered(f) || (companion(f) && answered(companion(f))));
  const send = () => {
    if (!ready()) return;
    const content = {};
    for (const f of q.fields) { const v = fieldAnswer(f, values[f.id]); if (v !== undefined) content[f.id] = v; }
    answer("accept", content);
  };
  const submit = button(several ? "Submit Answers" : "Submit", "primary", send);
  const changed = () => { submit.disabled = !ready(); };

  const box = (f, placeholder) => {
    const input = document.createElement("input");
    input.type = f.kind === "number" ? "number" : f.secret ? "password" : "text";
    if (f.kind === "number") input.step = f.integer ? "1" : "any";
    input.placeholder = placeholder;
    input.setAttribute("aria-label", placeholder);
    input.value = values[f.id] ?? "";
    input.addEventListener("input", () => { values[f.id] = input.value; changed(); });
    return input;
  };
  let pickNumber = null;   // the one choice question's rows, by number

  for (const f of questions) {
    const wrap = document.createElement("div");
    wrap.className = "field";
    if (f.title && f.kind !== "toggle") wrap.append(span("label" + (several ? " several" : ""), f.title));
    if (f.detail && (several || !f.title)) wrap.append(span("detail", f.detail));
    if (f.kind === "choice" || f.kind === "multiChoice") {
      const multi = f.kind === "multiChoice";
      const preview = document.createElement("pre");
      preview.className = "option-preview";
      preview.hidden = true;
      const show = (o) => { preview.hidden = !o.preview; preview.textContent = o.preview || ""; };
      const rows = f.options.map((o, i) => {
        const row = document.createElement("button");
        row.type = "button";
        row.className = "option";
        row.setAttribute("role", multi ? "checkbox" : "radio");
        const text = span("option-text", "");
        text.append(span("", o.name));
        if (o.detail) text.append(span("detail", o.detail));
        row.append(span("option-mark", ""), text);
        if (!several && !multi && i < 9 && !touch) row.append(span("digit", i + 1));
        row.addEventListener("click", () => {
          if (multi) values[f.id] = values[f.id].includes(o.id) ? values[f.id].filter((id) => id !== o.id) : [...values[f.id], o.id];
          else values[f.id] = values[f.id] === o.id ? undefined : o.id;   // a second click clears it
          picked(o);
        });
        row.addEventListener("mouseenter", () => { if (o.preview) show(o); });
        return row;
      });
      const picked = (o) => {
        rows.forEach((row, i) => {
          const on = multi ? values[f.id].includes(f.options[i].id) : values[f.id] === f.options[i].id;
          row.setAttribute("aria-checked", on);
        });
        if (o) show(o);
        changed();
      };
      if (!several && !multi) pickNumber = (n) => {
        if (!f.options[n]) return false;
        values[f.id] = f.options[n].id;
        picked(f.options[n]);
        return true;
      };
      const group = document.createElement("div");
      group.setAttribute("role", multi ? "group" : "radiogroup");
      if (f.title || f.detail) group.setAttribute("aria-label", f.title || f.detail);
      group.append(...rows);
      wrap.append(group, preview);
      picked();
    } else if (f.kind === "toggle") {
      const row = document.createElement("label");
      row.className = "toggle";
      const input = document.createElement("input");
      input.type = "checkbox";
      input.checked = !!values[f.id];
      input.addEventListener("change", () => { values[f.id] = input.checked; });
      row.append(input, f.title || f.detail || "Yes");
      wrap.append(row);
    } else {
      wrap.append(box(f, f.kind === "number" ? (f.integer ? "A whole number" : "A number") : f.title || "Your answer"));
    }
    const other = companion(f);
    if (other) wrap.append(box(other, other.detail || other.title || "Other"));
    node.append(wrap);
  }
  node.append(cardActions(button("Skip", "", () => answer("decline")), submit));
  changed();
  node.addEventListener("submit", (e) => e.preventDefault());
  node.addEventListener("keydown", (e) => {
    if (e.isComposing || e.metaKey || e.ctrlKey || e.altKey) return;
    const typingIn = e.target.matches("input:not([type=checkbox])");
    if (e.key === "Escape") answer("decline");
    else if (e.key === "Enter" && !e.target.matches("button:not(.option)")) send();
    else if (!typingIn && /^[1-9]$/.test(e.key) && pickNumber?.(Number(e.key) - 1)) { /* picked */ }
    else return;
    e.preventDefault();
    e.stopPropagation();
  });
  return node;
}

function button(text, cls, onClick) {
  const b = document.createElement("button");
  b.type = "button";
  b.textContent = text;
  if (cls) b.className = cls;
  b.addEventListener("click", onClick);
  return b;
}

// ---------- The composer's bar: status, chooser, context ring ----------
//
// The window's composer bar (ComposerBar.swift) and a device's are this one:
// `+`, what's out of the ordinary, one chooser for model and approvals, the
// context ring. What it offers comes from the Mac (`status`), so the window
// and a device show the same.

// The agent's name ("Claude"), as the chat's summary says.
function agentName() {
  return state.summary?.agentName || state.sessions.find((x) => x.id === state.current)?.agentName || "the agent";
}

// Under the pill, only what's out of the ordinary (as the window's bar).
function statusText(s, queuedCount) {
  if (!s) return { text: state.current ? "Connecting…" : "" };
  if (typing.waiting) return { text: "Sends when " + (s.otherApp || "the other app") + " finishes…" };
  switch (s.phase) {
    case "starting": return { text: "Starting " + agentName() + "…" };
    case "running":
      return { text: queuedCount === 0 ? "" : queuedCount === 1 ? "Your message sends when this turn ends"
        : "Your messages send together when this turn ends" };
    case "closed": return { text: s.closedReason || "This chat has ended", cls: "error" };
    default: return { text: "" };
  }
}

// The round button: Stop while a turn runs (on a phone, Send once something's
// typed: it has no Return to queue it with), Send otherwise.
function sendMode(s, typed) {
  if (s?.phase === "running" && !(touch && typed)) return "stop";
  if (s?.phase === "closed" && s.canReconnect) return "reconnect";
  return "send";
}

function renderStatus() {
  const s = state.status;
  const typed = !!el.input.value.trim() || attached();
  const mode = sendMode(s, typed);
  el.send.dataset.mode = mode;
  el.send.setAttribute("aria-label", { stop: "Stop", reconnect: "Reconnect" }[mode] || "Send");
  el.send.title = { stop: "Stop this turn (⎋)", reconnect: "Reconnect" }[mode] || "Send (↩)";
  // Solid while the chat's ready, typed or not (as the window's): an empty
  // Send does nothing. Dimmed only while there's no agent to send to.
  el.send.disabled = !s || (s.phase === "closed" && mode !== "reconnect") || s.phase === "starting";
  const off = !s || s.phase === "starting" || s.phase === "closed";
  el.composer.classList.toggle("off", off);
  el.input.disabled = !!s && s.phase === "closed";
  const suggestion = !el.input.value && !attached() ? s?.suggestion : null;
  el.input.placeholder = mode === "reconnect" ? agentName() + " stopped. Reconnect to keep going"
    : s?.phase === "closed" ? "This chat has ended"
    : suggestion || "Message " + agentName() + "…" + (touch ? "" : "   / for commands, @ for files");
  el.useSuggestion.hidden = !(touch && suggestion && !off);
  const { text, cls } = commandHint(s) || statusText(s, s?.queue?.length || 0);
  el.status.textContent = text;
  el.status.className = "status" + (cls ? " " + cls : "");
  el.status.title = text;
  renderRing(s?.usage);
  renderChooser(s);
  renderWorkingOn(s?.workingOn);
}

// What you're working on here (WorkingOn): the job,
// and over them, asked for, the jobs before it with when each began.
const noteBar = {
  history: $("working-on-history"), title: $("working-on-title"), lock: $("working-on-lock"),
  clock: $("working-on-clock"), hide: $("working-on-hide"), bar: el.workingOn.querySelector(".wo-bar"),
  again: $("working-on-again"), show: $("working-on-show"), past: $("working-on-past"),
  open: new Set(),   // the chats whose history is open
  drawn: null,
};
// On this page's own chat bar; over the window's, where the page ends.
if (!transcriptOnly) el.pillBox.prepend(el.workingOn);

const clockTime = (t) => new Date(t).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
function dayName(t) {
  const day = (d) => new Date(d).setHours(0, 0, 0, 0);
  const ago = Math.round((day(Date.now()) - day(t)) / 86400000);
  if (ago === 0) return "Today";
  if (ago === 1) return "Yesterday";
  return new Date(t).toLocaleDateString([], { weekday: "short", month: "short", day: "numeric" });
}

function renderWorkingOn(w) {
  // Hidden, it's a clock under the chat bar (the window's own has its own).
  const hidden = !!w?.isHidden && !transcriptOnly;
  const open = noteBar.open.has(state.current) && (hidden || w?.jobs.length > 0);
  const shown = hidden ? open : !!w && !w.isHidden && w.jobs.length > 0;
  const drawn = JSON.stringify([w, open, state.current, dayName(Date.now())]);
  if (drawn === noteBar.drawn) return;
  noteBar.drawn = drawn;
  el.workingOn.hidden = !shown;
  el.pillBox.classList.toggle("noted", shown && !transcriptOnly);
  noteBar.past.hidden = !hidden;
  for (const b of [noteBar.clock, noteBar.past]) b.setAttribute("aria-expanded", String(open));
  if (!shown) return;
  noteBar.bar.hidden = hidden;
  noteBar.again.hidden = !hidden;
  noteBar.show.checked = false;
  noteBar.history.hidden = !open;
  if (open) drawNoteHistory(hidden ? w.jobs : w.jobs.slice(0, -1));
  if (hidden) return;
  noteBar.bar.classList.toggle("open", open);
  noteBar.lock.hidden = !w.isLocked;
  // Not under what you're writing in it.
  if (document.activeElement !== noteBar.title) noteBar.title.textContent = w.jobs.at(-1).text;
}

function drawNoteHistory(jobs) {
  const list = document.createElement("dl");
  const add = (tag, cls, text) => {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    node.textContent = text;
    list.append(node);
  };
  let day = null;
  for (const job of jobs) {
    if (dayName(job.since) !== day) { day = dayName(job.since); add("dt", "day", day); }
    add("dt", "", (job.isOlder ? "before " : "") + clockTime(job.since));
    add("dd", "", job.text);
    add("dd", "took", job.worked || "");
  }
  if (!jobs.length) add("dd", "day", "Nothing before this yet");
  noteBar.history.replaceChildren(list);
  noteBar.history.scrollTop = noteBar.history.scrollHeight;   // the latest is nearest
}

// The title, edited in place: Return or a click away keeps it, Esc doesn't.
const noteTitle = () => state.status?.workingOn?.jobs?.at(-1)?.text || "";
noteBar.title.addEventListener("focus", () => { noteBar.editing = state.current; });
noteBar.title.addEventListener("keydown", (e) => {
  if (e.isComposing || (e.key !== "Enter" && e.key !== "Escape")) return;
  e.preventDefault();
  e.stopPropagation();
  if (e.key === "Escape") noteBar.title.textContent = noteTitle();
  noteBar.title.blur();
});
noteBar.title.addEventListener("blur", async () => {
  const text = noteBar.title.textContent.trim().replace(/\s+/g, " ");
  const chat = noteBar.editing;
  noteBar.title.scrollLeft = 0;
  if (chat === state.current && text && text !== noteTitle()
    && await command("workingOn", { action: "rename", text }, null, chat)) return;   // its new words come with the next state
  noteBar.title.textContent = noteTitle();
});
noteBar.lock.addEventListener("click", () => command("workingOn", { action: "unlock" }, noteBar.lock));
for (const b of [noteBar.clock, noteBar.past]) {
  b.addEventListener("click", () => {
    if (!noteBar.open.delete(state.current)) noteBar.open.add(state.current);
    renderWorkingOn(state.status?.workingOn);
  });
}
noteBar.hide.addEventListener("click", () => { noteBar.open.delete(state.current); command("workingOn", { action: "hide" }, noteBar.hide); });
noteBar.show.addEventListener("change", async () => {
  if (await command("workingOn", { action: "show" }, noteBar.show)) noteBar.open.delete(state.current);
  else noteBar.show.checked = false;
  renderWorkingOn(state.status?.workingOn);
});
// The chooser's sections, from what the Mac says the chat has: who it's
// signed in as, Claude's model and effort (or another agent's own models),
// approvals — as the window's chooser (ComposerBar.chooserMenu).
function chooserSections(s) {
  const sections = [];
  if (s?.account?.length) {
    sections.push({ title: "Account", items: s.account.map((line, i) => ({ label: line, disabled: true, detail: i > 0 })) });
  }
  const c = s?.claude;
  if (c) {
    const pick = (m) => ({ label: m.name, checked: m.id === c.currentModel, run: () => command("claudeModel", { model: m.id }) });
    const items = c.models.map(pick);
    if (c.older.length) items.push({ label: "Older", more: c.older.map(pick) });
    items.push({ label: "Other model id…", run: () => otherModelID(c) });
    sections.push({ title: "Model", items });
    sections.push({ title: "Effort", items: c.efforts.map((e) => ({
      label: e.name, checked: e.id === c.currentEffort, run: () => command("claudeEffort", { effort: e.id }),
    })) });
  }
  if (s?.models?.length > 1) {
    sections.push({ title: "Model", items: s.models.map((m) => ({
      label: m.name, checked: m.id === s.currentModel, run: () => command("model", { model: m.id }),
    })) });
  }
  return sections;
}

// The approval mode's own menu: what the agent offers (Auto, Plan, …).
function modeSections(s) {
  if (!(s?.modes?.length > 1)) return [];
  return [{ title: "Approvals", items: s.modes.map((m) => ({
    label: m.name, checked: m.id === (s.currentMode || s.modes[0].id), run: () => command("mode", { mode: m.id }),
  })) }];
}

// The chooser's title: Claude's model and effort ("Opus 5.5 · High"), else
// what each section has picked ("o3") — just the first when narrow.
function chooserTitle(sections, narrow, claude) {
  const parts = claude ? [claude.model, claude.effort]
    : sections.filter((sec) => sec.title !== "Account").map((sec) => sec.items.find((i) => i.checked)?.label);
  return (narrow ? parts.filter(Boolean).slice(0, 1) : parts.filter(Boolean)).join(" · ");
}

// "Other model id…": any model `claude --model` takes, kept in the chooser after.
function otherModelID(c) {
  const shown = c.models.concat(c.older).some((m) => m.id === c.currentModel) ? "" : c.currentModel;
  const id = prompt("Use another Claude model\n\nEnter a model id as `claude --model` accepts it, e.g. claude-sonnet-5-5. "
    + "The sandbox's Claude Code must be new enough to know the model.", shown || "");
  if (id == null || !id.trim()) return;
  if (/\s/.test(id.trim())) { flash("A model id can’t contain spaces."); return; }
  command("claudeModel", { model: id.trim() });
}

function renderChooser(s) {
  const sections = chooserSections(s);
  const narrow = el.composer.clientWidth < 420;
  const title = chooserTitle(sections, narrow, s?.claude);
  el.chooser.hidden = !title;
  el.chooserTitle.textContent = title;
  el.chooser.title = sections.filter((sec) => sec.title !== "Account")
    .map((sec) => sec.title + ": " + (sec.items.find((i) => i.checked)?.label || "")).join("\n");
  el.chooser.setAttribute("aria-label", "Model and options: " + title);
  const mode = modeSections(s)[0]?.items.find((i) => i.checked)?.label || "";
  el.mode.hidden = !mode;
  el.modeTitle.textContent = mode;
  el.mode.title = "Approvals: " + mode;
  el.mode.setAttribute("aria-label", "Approvals: " + mode);
  // Whose Claude and where it runs, beside +; not when narrow (as the window's).
  el.place.hidden = !s?.place || narrow;
  el.place.textContent = s?.place || "";
  el.place.title = s?.place || "";
  // No room even for the model: it's in the ring's menu.
  if (title && narrow && !el.ring.hidden) {
    const bar = el.ring.parentElement;
    el.chooser.hidden = bar.scrollWidth > bar.clientWidth;
  }
}

// The ring's menu: how full and what it cost, then the chooser's sections, the
// account's saying where it runs too (the bar has no room for that either).
function detailSections(s) {
  const usage = readoutText(s?.usage);
  const sections = chooserSections(s);
  if (s?.place) {
    const who = { label: s.place, disabled: true };
    if (s.account?.length) sections[0].items[0] = who;
    else sections.unshift({ title: "Account", items: [who] });
  }
  return [{ title: "Session", items: usage ? [{ label: usage, disabled: true }] : [] }, ...sections];
}

el.chooser.addEventListener("click", () => openMenu(el.chooser, chooserSections(state.status)));
el.ring.addEventListener("click", () => openMenu(el.ring, detailSections(state.status)));
el.mode.addEventListener("click", () => openMenu(el.mode, modeSections(state.status)));
// Narrow, the chooser says just the model; and what's under the transcript
// (cards, composer) is what the jump-to-newest button sits above.
const belowSizes = new ResizeObserver(() => {
  renderChooser(state.status);
  document.documentElement.style.setProperty("--below", (el.cards.offsetHeight + (transcriptOnly ? el.workingOn.offsetHeight : el.composer.offsetHeight)) + "px");
});
belowSizes.observe(el.composer);
belowSizes.observe(el.cards);
belowSizes.observe(el.workingOn);

// The context window's fill: green, orange from 70 %, red from 90 % (where
// auto-compact comes); hover says how full and what it's cost.
function ringLevel(fraction) { return fraction >= 0.9 ? "full" : fraction >= 0.7 ? "high" : "ok"; }

function readoutText(usage) {
  if (!usage) return "";
  const percent = usage.size > 0 ? Math.floor((Math.max(usage.used, 0) / usage.size) * 100) : null;
  return [percent != null ? percent + "% context" : null, usage.cost != null ? "$" + usage.cost.toFixed(2) : null]
    .filter(Boolean).join(" · ");
}

function renderRing(usage) {
  const fraction = usage?.size > 0 ? Math.min(Math.max(usage.used / usage.size, 0), 1) : null;
  const text = readoutText(usage);
  el.ring.hidden = !text;
  el.ring.title = text;
  el.ring.setAttribute("aria-label", text);
  el.ring.classList.toggle("ringless", fraction == null);
  el.ringText.textContent = fraction == null ? text : "";
  if (fraction != null) {
    el.ring.dataset.level = ringLevel(fraction);
    el.ring.style.setProperty("--fill", String(Math.round(fraction * 100)));
  }
}

// ---------- A menu over a control (the chooser, +) ----------

// Sections of items ({label, checked, run}), above the control (the bar is at
// the bottom); arrows move, Return picks, Esc or a click outside closes.
let openedMenu = null;

function openMenu(anchor, sections) {
  if (openedMenu?.anchor === anchor) return closeMenu();   // a second click closes it
  closeMenu();
  if (!sections.some((sec) => sec.items.length)) return;
  const menu = document.createElement("div");
  menu.className = "menu";
  menu.setAttribute("role", "menu");
  const buttons = [];
  for (const sec of sections) {
    if (!sec.items.length) continue;
    if (menu.childElementCount) menu.append(Object.assign(document.createElement("hr"), { className: "menu-rule" }));
    if (sec.title) menu.append(span("menu-head", sec.title));
    for (const item of sec.items) {
      if (item.disabled) {
        // Information (who it's signed in as), not a choice.
        menu.append(span("menu-note" + (item.detail ? " detail" : ""), item.label));
        continue;
      }
      const b = menuButton(item);
      menu.append(b);
      buttons.push(b);
      if (item.more) {
        // Older models: shown under it when it's opened (a submenu, inline).
        b.classList.add("more");
        b.setAttribute("aria-expanded", "false");
        const inner = item.more.map((sub) => { const x = menuButton(sub); x.classList.add("inner"); x.hidden = true; return x; });
        b.addEventListener("click", (e) => {
          e.stopPropagation();
          const open = b.getAttribute("aria-expanded") !== "true";
          b.setAttribute("aria-expanded", String(open));
          for (const x of inner) x.hidden = !open;
          buttons.splice(buttons.indexOf(b) + 1, open ? 0 : inner.length, ...(open ? inner : []));
        });
        menu.append(...inner);
        // Open already when the current one's in it.
        if (item.more.some((sub) => sub.checked)) b.click();
      }
    }
  }
  menu.addEventListener("keydown", (e) => {
    const at = buttons.indexOf(document.activeElement);
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      const next = (at + (e.key === "ArrowDown" ? 1 : -1) + buttons.length) % buttons.length;
      buttons[next].focus();
    } else if (e.key === "Escape") {
      e.preventDefault();
      closeMenu();
      anchor.focus();
    }
  });
  document.body.append(menu);
  // Above the control, its leading edge on the control's (kept on screen).
  const r = anchor.getBoundingClientRect();
  const width = menu.offsetWidth;
  menu.style.left = Math.max(8, Math.min(r.left, innerWidth - width - 8)) + "px";
  menu.style.bottom = (innerHeight - r.top + 6) + "px";
  menu.style.maxHeight = Math.max(120, r.top - 14) + "px";   // all the room there is; it scrolls past that
  openedMenu = { anchor, menu };
  anchor.setAttribute("aria-expanded", "true");
  (buttons.find((b) => b.classList.contains("checked")) || buttons[0]).focus();
}

function menuButton(item) {
  const b = document.createElement("button");
  b.type = "button";
  b.className = "menu-item" + (item.checked ? " checked" : "");
  b.setAttribute("role", item.checked != null ? "menuitemradio" : "menuitem");
  if (item.checked != null) b.setAttribute("aria-checked", String(!!item.checked));
  b.textContent = item.label;
  if (item.run) b.addEventListener("click", () => { closeMenu(); item.run(); });
  return b;
}

function closeMenu() {
  if (!openedMenu) return;
  openedMenu.anchor.setAttribute("aria-expanded", "false");
  openedMenu.menu.remove();
  openedMenu = null;
}

addEventListener("mousedown", (e) => {
  if (openedMenu && !openedMenu.menu.contains(e.target) && !openedMenu.anchor.contains(e.target)) closeMenu();
}, true);
addEventListener("blur", closeMenu);

// `+`: what you can add to a message.
function plusSections() {
  return [{ items: [
    state.config?.canAttachFiles ? { label: "Attach Files…", run: () => tellMac("attachFiles") }
      : { label: "Attach Images…", run: () => el.file.click() },
    { label: "Mention a File", run: startMention },
  ] }];
}

el.plus.addEventListener("click", () => openMenu(el.plus, plusSections()));

// The window hands the keyboard to the chat: to the open question, else the message box.
window.sandshellFocusComposer = () => {
  const question = el.cards.querySelector('[data-card="question"]');
  // A field of the card being typed in keeps it.
  if (!question?.contains(document.activeElement)) (question || el.input).focus();
};

// ---------- Composer ----------

const touch = matchMedia("(pointer: coarse)").matches;

el.input.addEventListener("input", () => { typing.waiting = false; fieldChanged(); findCompletions(); draftTyped(); });
el.input.addEventListener("keydown", (e) => {
  if (!e.isComposing && typingKey(e)) { e.preventDefault(); return; }
  // Enter sends on a keyboard computer (while a turn runs, it waits for it);
  // on a phone it's a new line (the send button sends). ⇧ or ⌥ Return: a new line.
  if (e.key === "Enter" && !e.shiftKey && !e.altKey && !e.isComposing && (!touch || e.metaKey || e.ctrlKey)) {
    e.preventDefault();
    submit();
  } else if (e.key === "Escape" && !e.isComposing && state.status?.phase === "running") {
    // Esc stops the turn, as in the window.
    e.preventDefault();
    command("cancel", {});
  }
});
el.composer.addEventListener("submit", (e) => {
  e.preventDefault();
  // The round button in Stop stops, whatever's typed (Return queues it).
  if (el.send.dataset.mode === "stop" && e.submitter === el.send) { command("cancel", {}); return; }
  if (el.send.dataset.mode === "reconnect") { command("reconnect", {}, el.send); return; }
  submit();
});

function autosize() {
  el.input.style.height = "auto";
  el.input.style.height = Math.min(el.input.scrollHeight, innerHeight * 0.4) + "px";
}

// ---------- Typing: / commands, @ files, what you sent before, the draft ----------

// The window's composer (ChatComposerView, ComposerHistory) in the page. What
// a token could be is the Mac's answer (`complete`), so both find the same.
const typing = {
  page: Math.random().toString(36).slice(2) + Date.now().toString(36),   // this page, in a draft's `by`
  items: [], at: 0, token: null,   // the list open over the pill, for this token
  commands: [],                    // names last found: the ghost text's, once the list's put away
  asked: 0,
  files: new Set(),                // paths picked from it: they go with the message while it names them
  walk: null,                      // ↑/↓ through what was sent: {entries, index, draft}
  synced: null,                    // the draft as this page and the Mac last agreed (null: not yet)
  seen: null,                      // the Mac's last draft, whoever's
  saver: null, saving: Promise.resolve(),
  kept: new Map(),                 // images attached in chats left open
  waiting: false,                  // sends when the other app's turn ends
};

const attached = () => state.pending.length + state.held.length > 0;

function fieldChanged() {
  autosize();
  renderMirror();
  renderStatus();
}

// The whole field, caret at its end (not typing: nothing's looked up, or saved).
function setField(text) {
  closeCompletions();
  el.input.value = text;
  el.input.setSelectionRange(text.length, text.length);
  fieldChanged();
}

// As if typed (⌘Z takes it back), over `start`–`end`.
function typeText(text, start, end) {
  el.input.focus();
  el.input.setSelectionRange(start, end);
  if (!document.execCommand("insertText", false, text)) {
    el.input.setRangeText(text, start, end, "end");
    el.input.dispatchEvent(new Event("input"));
  }
}

// The `/…` (only at the very start) or `@…` the caret's at the end of.
function tokenAtCaret() {
  const { value, selectionStart: caret, selectionEnd } = el.input;
  if (caret !== selectionEnd) return null;
  let start = caret;
  while (start > 0 && !/\s/.test(value[start - 1])) start--;
  const text = value.slice(start, caret);
  return (text[0] === "/" && start === 0) || text[0] === "@" ? { text, start, end: caret } : null;
}

async function findCompletions() {
  const token = tokenAtCaret();
  const asked = ++typing.asked;
  if (!token) return closeCompletions();
  const r = await askMac("complete", { token: token.text });
  if (asked !== typing.asked) return;   // typed on since
  const items = r?.items || [];
  if (token.text[0] === "/") typing.commands = items.map((i) => i.value);
  if (!items.length) { closeCompletions(); renderMirror(); return; }
  typing.items = items;
  typing.token = token;
  typing.at = 0;
  el.completions.replaceChildren(...items.map((item, i) => {
    const row = document.createElement("div");
    row.className = "completion";
    row.id = "completion-" + i;
    row.setAttribute("role", "option");
    row.append(span("title", item.title));
    if (item.detail) row.append(span("detail", item.detail));
    // Down, not click: the field keeps the keyboard.
    row.addEventListener("mousedown", (e) => e.preventDefault());
    row.addEventListener("click", () => acceptCompletion(item));
    return row;
  }));
  el.completions.hidden = false;
  moveCompletion(0);
}

const completing = () => !el.completions.hidden;

function closeCompletions() {
  typing.asked++;   // an answer on its way is late
  typing.items = [];
  typing.token = null;
  el.completions.hidden = true;
  el.input.removeAttribute("aria-activedescendant");
}

function moveCompletion(by) {
  typing.at = Math.max(0, Math.min(typing.items.length - 1, typing.at + by));
  [...el.completions.children].forEach((row, i) => row.setAttribute("aria-selected", String(i === typing.at)));
  el.completions.children[typing.at]?.scrollIntoView({ block: "nearest" });
  el.input.setAttribute("aria-activedescendant", "completion-" + typing.at);
  renderMirror();
}

function acceptCompletion(item) {
  const token = typing.token;
  if (!item || !token) return;
  if (item.kind === "file") typing.files.add(item.value);
  closeCompletions();
  typeText((item.kind === "file" ? "@" : "/") + item.value + " ", token.start, token.end);
}

// The caret moved off the token: the list goes (or follows it to another).
document.addEventListener("selectionchange", () => {
  if (document.activeElement !== el.input) return;
  if (completing()) {
    const token = tokenAtCaret();
    if (token?.text !== typing.token?.text || token?.start !== typing.token?.start) findCompletions();
  }
  renderMirror();
});
el.input.addEventListener("blur", () => closeCompletions());

// The rest of the /command being typed: the list's highlighted one while
// it's open, else the first that continues it (CommandGhost).
function commandGhost() {
  const text = el.input.value;
  if (!/^\/\S+$/.test(text) || el.input.selectionStart !== text.length || el.input.selectionEnd !== text.length) return "";
  const typed = text.slice(1).toLowerCase();
  const continues = (name) => name.length > typed.length && name.toLowerCase().startsWith(typed);
  const names = completing() ? [typing.items[typing.at]?.value || ""] : [...typing.commands].sort();
  return names.find(continues)?.slice(typed.length) || "";
}

// The files picked with @ that the message still names.
function mentionedFiles(text) {
  return [...typing.files].filter((path) => mentionAt(text, path) >= 0);
}

function mentionAt(text, path, from = 0) {
  for (let i = text.indexOf("@" + path, from); i >= 0; i = text.indexOf("@" + path, i + 1)) {
    const next = text[i + 1 + path.length];
    if ((i === 0 || /\s/.test(text[i - 1])) && (next === undefined || !/[\w\/-]/.test(next))) return i;
  }
  return -1;
}

function renderMirror() {
  const text = el.input.value;
  const nodes = [];
  let at = 0;
  const marks = [...typing.files].flatMap((path) => {
    const found = [];
    for (let i = mentionAt(text, path); i >= 0; i = mentionAt(text, path, i + 1)) found.push([i, i + 1 + path.length]);
    return found;
  }).sort((a, b) => a[0] - b[0]);
  for (const [start, end] of marks) {
    if (start < at) continue;
    nodes.push(document.createTextNode(text.slice(at, start)), span("mention", text.slice(start, end)));
    at = end;
  }
  nodes.push(document.createTextNode(text.slice(at)));
  const ghost = commandGhost();
  if (ghost) nodes.push(span("ghost", ghost));
  el.mirror.replaceChildren(...nodes);
  el.mirror.scrollTop = el.input.scrollTop;
}
el.input.addEventListener("scroll", () => { el.mirror.scrollTop = el.input.scrollTop; });

// + ▸ Mention a File: an @ at the caret (a space first if it would join a word).
function startMention() {
  const { value, selectionStart, selectionEnd } = el.input;
  typeText(selectionStart > 0 && !/\s/.test(value[selectionStart - 1]) ? " @" : "@", selectionStart, selectionEnd);
}

function useSuggestion() {
  const text = state.status?.suggestion;
  if (!text || el.input.value || attached()) return false;
  typeText(text, 0, 0);
  return true;
}
el.useSuggestion.addEventListener("click", useSuggestion);

// What you sent in this chat, oldest first, without one repeated straight after itself.
function sentTexts() {
  const texts = [];
  for (const id of state.order) {
    const item = state.items.get(id);
    const text = item?.kind === "user" ? item.text : id.startsWith("tool-local-") ? item?.tool?.title : null;
    if (text?.trim() && text !== texts.at(-1)) texts.push(text);
  }
  return texts;
}

// The recalled message the field shows, unchanged (editing one ends the walk).
const walking = () => !!typing.walk && typing.walk.entries[typing.walk.index] === el.input.value;

// ↑ in an empty field: the last message sent; on a recalled one (caret on its
// first line), the one before. False: the key moves the caret as usual.
function recallOlder() {
  const { value, selectionStart, selectionEnd } = el.input;
  if (!value && !attached()) {
    const entries = sentTexts();
    typing.walk = { entries, index: entries.length, draft: value };
  } else if (!walking() || selectionStart !== selectionEnd || value.slice(0, selectionStart).includes("\n")) {
    return false;
  }
  if (typing.walk.index > 0) setField(typing.walk.entries[--typing.walk.index]);
  return true;
}

// ↓ on a recalled one (caret on its last line): the next, past the newest the draft.
function recallNewer() {
  const { value, selectionStart, selectionEnd } = el.input;
  if (!walking() || selectionStart !== selectionEnd || value.slice(selectionEnd).includes("\n")) return false;
  if (typing.walk.index + 1 < typing.walk.entries.length) setField(typing.walk.entries[++typing.walk.index]);
  else endWalk();
  return true;
}

function endWalk() {
  const { draft } = typing.walk;
  typing.walk = null;
  setField(draft);
}

// A key the list, the ghost text, a suggestion or the history takes.
function typingKey(e) {
  if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return false;
  if (completing()) {
    switch (e.key) {
      case "ArrowDown": moveCompletion(1); return true;
      case "ArrowUp": moveCompletion(-1); return true;
      case "Enter": case "Tab": acceptCompletion(typing.items[typing.at]); return true;
      case "Escape": closeCompletions(); renderMirror(); return true;
    }
  }
  switch (e.key) {
    case "Tab": {
      const ghost = commandGhost();
      if (!ghost) return useSuggestion();
      typeText(el.input.value + ghost + " ", 0, el.input.value.length);
      return true;
    }
    case "ArrowUp": return recallOlder();
    case "ArrowDown": return recallNewer();
    case "Escape":
      if (!walking()) return false;
      endWalk();
      return true;
  }
  return false;
}

// Where a `!` or `&` line runs, while it's typed.
function commandHint(s) {
  const sigil = el.input.value.trimStart()[0];
  if (!s?.runs || (sigil !== "!" && sigil !== "&")) return null;
  return { cls: "hint", text: sigil === "!" ? s.runs.sandbox
    : state.config?.canRunOnMac ? s.runs.mac : "& runs on the Mac only from Sandshell’s window there" };
}

// A command that says nothing when it fails (the Mac's away: typing goes on).
async function askMac(name, body, session = state.current) {
  if (!session) return null;
  try {
    if (native) {
      const r = await native.postMessage({ name, body: JSON.stringify(body) });
      return r.status === 200 ? JSON.parse(r.body || "{}") : null;
    }
    const r = await post(`/api/sessions/${session}/${name}`, body);
    return r.ok ? await r.json() : null;
  } catch { return null; }
}

// The draft is the chat's, kept on the Mac: what's typed here shows in its
// window and on your other devices, and is there when you come back.
function draftTyped() {
  clearTimeout(typing.saver);
  // Soon in the window (it may close under the page), less often over a network.
  typing.saver = setTimeout(saveDraft, native ? 80 : 400);
}

function saveDraft(session = state.current) {
  clearTimeout(typing.saver);
  if (transcriptOnly || typing.synced === null || !session) return;   // nothing agreed: it isn't this page's to change
  const text = walking() ? typing.walk.draft : el.input.value;
  if (text === typing.synced) return;
  typing.synced = text;
  // One after another: a slow one mustn't land on a newer.
  typing.saving = typing.saving.then(() => askMac("draft", { text, by: typing.page }, session));
}
addEventListener("pagehide", () => saveDraft());
document.addEventListener("visibilitychange", () => { if (document.hidden) saveDraft(); });

// To another chat: this one's draft is saved, its pictures wait for it.
function leaveDraft(next) {
  saveDraft();
  if (state.current) typing.kept.set(state.current, state.pending);
  state.pending = typing.kept.get(next) || [];
  typing.kept.delete(next);
  Object.assign(typing, { synced: null, seen: null, walk: null, waiting: false, commands: [] });
  typing.files.clear();
  setField("");
  renderAttachments();
}

// The chat's draft as the Mac has it: the first time, into the field; after
// that when another page changed it (unless it's being typed over here) or
// the Mac did (a message that came back).
function takeDraft() {
  const d = state.status?.draft;
  if (!d || transcriptOnly) return;
  const key = d.by + "\n" + d.text;
  if (typing.synced === null) {
    const typed = el.input.value;   // before the chat arrived
    typing.synced = d.text;
    if (d.text !== typed) setField([d.text, typed].filter(Boolean).join("\n\n"));
    if (typed) draftTyped();
  } else if (key !== typing.seen && d.by !== typing.page && d.text !== typing.synced
      && (d.by === "mac" || el.input.value === typing.synced)) {
    typing.walk = null;
    typing.synced = d.text;
    setField(d.text);
  }
  typing.seen = key;
}

// Another app is mid-turn in this conversation: a message now would fork it.
function askToWait(app) {
  const name = app[0].toUpperCase() + app.slice(1);
  askChoice(name + " is still working in this conversation",
    "Sending now starts a second line of conversation alongside it, and neither side sees the other’s replies. "
    + "Send yours when it finishes, or send it now anyway.",
    [["Cancel", null], ["Send Anyway", () => submit(true)], ["Send When It Finishes", () => {
      typing.waiting = Date.now();
      renderStatus();
      sendWaiting();
    }]]);
}

function sendWaiting() {
  if (!typing.waiting || state.status?.otherApp) return;
  // Not for an app that never said it was done (half an hour).
  const late = Date.now() - typing.waiting > 30 * 60 * 1000;
  typing.waiting = false;
  renderStatus();
  // A moment for its last lines to land.
  const session = state.current;
  if (!late) setTimeout(() => { if (state.current === session) submit(true); }, 1500);
}

function askChoice(title, text, choices) {
  const box = document.createElement("dialog");
  box.className = "choice";
  const h = document.createElement("h3");
  h.textContent = title;
  const p = document.createElement("p");
  p.textContent = text;
  const actions = document.createElement("div");
  actions.className = "actions";
  choices.forEach(([label, run], i) => actions.append(
    button(label, i === choices.length - 1 ? "primary" : "", () => { box.close(); run?.(); })));
  box.append(h, p, actions);
  box.addEventListener("close", () => { box.remove(); el.input.focus(); });
  document.body.append(box);
  box.showModal();
  actions.lastChild.focus();
}

// `anyway`: though another app is mid-turn (it was asked).
async function submit(anyway = false) {
  const text = el.input.value.trim();
  if (!text && !attached()) {
    if (state.status?.phase === "running" && !anyway) command("cancel", {});
    return;
  }
  closeCompletions();
  typing.waiting = false;
  typing.walk = null;
  const pictures = state.pending, held = state.held, files = mentionedFiles(text);
  const images = pictures.map(({ name, mimeType, data }) => ({ name, mimeType, data }));
  const session = state.current;
  // Shown now; the Mac's item replaces it (`settleOutbox`).
  const client = crypto.randomUUID?.() || String(Date.now()) + Math.random().toString(16).slice(2);
  const m = { client, node: sendingNode(text, [...pictures, ...held], client), item: null, queued: false };
  state.outbox.push(m);
  el.transcript.append(m.node);
  state.pending = [];
  state.held = [];   // the Mac says what's left (`held`)
  setField("");
  saveDraft();
  renderAttachments();
  scrollToBottom();
  const sent = await sendMessage({ text, images, client, files, held: held.map((h) => h.id), anyway }, session);
  if (state.current !== session || !state.outbox.includes(m)) return;
  if (!sent || sent.busy) {
    // Not sent: it goes back in the composer (unless something new is there).
    m.node.remove();
    state.outbox.splice(state.outbox.indexOf(m), 1);
    if (!el.input.value.trim() && !state.pending.length) {
      state.pending = pictures;
      setField(text);
      saveDraft();
      renderAttachments();
    }
    if (sent?.busy) askToWait(sent.busy);
    return;
  }
  m.item = sent.item || null;
  m.queued = !!sent.queued;
  m.at = Date.now();
  // Neither (the Mac sends it once it has caught up): it shows when it goes.
  if (!m.item && !m.queued) { m.node.remove(); state.outbox.splice(state.outbox.indexOf(m), 1); }
  settleOutbox();
}

// A send, tried again if the connection dropped (the same `client`: the Mac
// sends it once however often it's asked). The Mac's answer, or null.
async function sendMessage(body, session) {
  for (let attempt = 0; ; attempt++) {
    const r = await command("send", body, null, session, attempt < 3);
    if (r !== "unreachable") return r || null;
    await new Promise((resolve) => setTimeout(resolve, 1000 * 2 ** attempt));
  }
}

el.file.addEventListener("change", async () => {
  await attach([...el.file.files]);
  el.file.value = "";
});

// Images pasted into the message box (a screenshot, a copied photo) attach;
// text pastes as usual.
el.input.addEventListener("paste", (e) => {
  const files = [...(e.clipboardData?.items || [])].filter((item) => item.kind === "file");
  if (files.length && state.config?.canAttachFiles) {
    // In the window the Mac has the files themselves, whatever they are.
    e.preventDefault();
    tellMac("pasteFiles");
    return;
  }
  const images = files.filter((item) => item.kind === "file" && item.type.startsWith("image/"))
    .map((item) => item.getAsFile())
    .filter(Boolean);
  if (!images.length) return;
  e.preventDefault();
  const text = e.clipboardData.getData("text/plain");
  if (text) document.execCommand("insertText", false, text);
  attach(images);
});

// …and images dropped anywhere on the chat.
el.chatPane.addEventListener("dragover", (e) => {
  if ([...(e.dataTransfer?.items || [])].some((i) => i.kind === "file")) e.preventDefault();
});
el.chatPane.addEventListener("drop", (e) => {
  const files = [...(e.dataTransfer?.files || [])].filter((f) => f.type.startsWith("image/"));
  if (!files.length) return;
  e.preventDefault();
  attach(files);
});

async function attach(files) {
  for (const file of files) {
    try { state.pending.push(await shrink(file)); } catch { flash("Couldn’t read " + (file.name || "the image")); }
  }
  renderAttachments();
  renderStatus();
  el.input.focus();
}

// Photos from a phone are big: send at most 2048 px, as JPEG.
function shrink(file) {
  return new Promise((resolve, reject) => {
    const url = URL.createObjectURL(file);
    const img = new Image();
    img.onload = () => {
      const scale = Math.min(1, 2048 / Math.max(img.naturalWidth, img.naturalHeight));
      const canvas = document.createElement("canvas");
      canvas.width = Math.round(img.naturalWidth * scale);
      canvas.height = Math.round(img.naturalHeight * scale);
      canvas.getContext("2d").drawImage(img, 0, 0, canvas.width, canvas.height);
      const keepPNG = file.type === "image/png" && scale === 1;
      const type = keepPNG ? "image/png" : "image/jpeg";
      const dataURL = canvas.toDataURL(type, 0.85);
      URL.revokeObjectURL(url);
      // A pasted image has a generic name ("image.png"): call it what it is.
      const name = !file.name || /^image\.\w+$/.test(file.name) ? "Pasted image" : file.name;
      resolve({ name, mimeType: type, data: dataURL.split(",")[1], url: dataURL });
    };
    img.onerror = () => { URL.revokeObjectURL(url); reject(new Error("not an image")); };
    img.src = url;
  });
}

function renderAttachments() {
  el.attachments.hidden = !attached();
  const chip = (p, remove) => {
    const t = document.createElement("div");
    t.className = p.url ? "thumb" : "file";
    t.title = p.name;
    if (p.url) {
      const img = document.createElement("img");
      img.src = p.url;
      img.alt = p.name;
      t.append(img);
    } else {
      t.append(span("name", "📎 " + p.name));
    }
    const x = document.createElement("button");
    x.type = "button";
    x.textContent = "×";
    x.setAttribute("aria-label", "Remove " + p.name);
    x.addEventListener("click", remove);
    t.append(x);
    return t;
  };
  el.attachments.replaceChildren(
    ...state.pending.map((p) => chip(p, () => { state.pending = state.pending.filter((q) => q !== p); renderAttachments(); renderStatus(); })),
    ...state.held.map((h) => chip(h, () => tellMac("detach", { id: h.id }))));
}

// ---------- Commands ----------

// The Mac's answer (an object), or false; `retrying`: a dropped connection
// is "unreachable" (said nothing), for the caller to try again.
async function command(name, body, button, session = state.current, retrying = false) {
  if (!session) return false;
  if (button) button.disabled = true;
  try {
    if (native) {
      const r = await native.postMessage({ name, body: JSON.stringify(body ?? {}) });
      if (r.status >= 300) {
        const why = JSON.parse(r.body || "{}");
        if (why.busy) return why;
        flash(why.error || "Sandshell said no (" + r.status + ")");
        return false;
      }
      return JSON.parse(r.body || "{}") || {};
    }
    const r = await post(`/api/sessions/${session}/${name}`, body);
    if (!r.ok) {
      const why = await r.json().catch(() => ({}));
      if (why.busy) return why;   // asked about, not an error (`askToWait`)
      flash(why.error || "The Mac said no (" + r.status + ")");
      return false;
    }
    return (await r.json().catch(() => null)) || {};
  } catch (err) {
    if (retrying) return "unreachable";
    flash("Couldn’t reach the Mac");
    return false;
  } finally {
    if (button) button.disabled = false;
  }
}

function post(url, body) {
  return fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Sandshell": "1" },
    body: JSON.stringify(body),
  });
}

function flash(message) {
  el.status.className = "status error";
  el.status.textContent = message;
  el.status.title = message;
  setTimeout(renderStatus, 4000);
}

// ---------- /check: the flow, in this device's browser ----------

let checking = false;

async function runChecks() {
  if (checking) return;
  checking = true;
  el.checkResults.replaceChildren();
  const results = [];
  const report = (name, ok, detail = "") => {
    results.push({ name, ok, detail });
    const li = document.createElement("li");
    li.className = ok ? "pass" : "fail";
    li.append(span("mark", ok ? "✓" : "✕"), span("name", name));
    if (detail) li.append(span("detail", detail));
    el.checkResults.append(li);
  };
  const started = Date.now();
  try {
    const info = await (await fetch("/api/info")).json();
    report("Reached " + info.host, true);
    const check = info.sessions.find((s) => s.isCheck);
    if (!check) {
      report("Check session", false, "Turn on Help ▸ Remote Check Session on the Mac (a Debug build).");
      return;
    }
    await withSession(check.id, async (watch) => {
      await watch.until("state", () => true, 10000, "the check session's state");
      report("Opened the check session", true);
      await waitReady(watch);

      const hello = { text: "hello from " + deviceName(), images: [], client: "check-" + Date.now() };
      const sent = await command("send", hello, null, check.id);
      const pong = await watch.untilItem((i) => i.kind === "text" && /pong: hello from/.test(i.text || ""), 15000, "a pong");
      report("Sent a message and got the reply", !!pong, pong?.text || "");
      report("The send named its message", !!sent?.item && watch.item(sent.item)?.kind === "user", sent?.item || JSON.stringify(sent));
      await waitReady(watch);
      // Sent again (its answer lost): the same answer, and not sent twice.
      const users = watch.count((i) => i.kind === "user");
      const again = await command("send", hello, null, check.id);
      await new Promise((resolve) => setTimeout(resolve, 500));
      report("A send retried goes once", again?.item === sent?.item && watch.count((i) => i.kind === "user") === users);

      await command("send", { text: "image please", images: [] }, null, check.id);
      const image = await watch.untilItem((i) => i.kind === "image", 15000, "an image");
      let loaded = false;
      if (image) loaded = await loadImage(image.image);
      report("Received an image", !!image && loaded, image ? image.image : "");
      await waitReady(watch);

      const photo = await tinyPhoto();
      await command("send", { text: "", images: [photo] }, null, check.id);
      const got = await watch.untilItem((i) => i.kind === "text" && /I got 1 image/.test(i.text || ""), 15000, "the image acknowledged");
      report("Sent an image", !!got);
      await waitReady(watch);

      await command("send", { text: "ask permission", images: [] }, null, check.id);
      const perm = await watch.until("status", (s) => s?.permission, 15000, "a permission prompt");
      report("A permission prompt arrived", !!perm, perm?.permission?.title || "");
      if (perm) {
        // …and in the list, for Needs You to answer.
        const listed = (await (await fetch("/api/info")).json()).sessions.find((s) => s.id === check.id);
        report("The list carries the prompt", listed?.permission?.id === perm.permission.id);
        await command("permission", { permission: perm.permission.id, option: "allow_once" }, null, check.id);
        const answered = await watch.untilItem((i) => i.kind === "text" && /Permission: allow_once/.test(i.text || ""), 15000, "the answer");
        report("Answered it (Allow)", !!answered);
      }
      await waitReady(watch);

      await command("send", { text: "ask a question", images: [] }, null, check.id);
      const q = await watch.until("status", (s) => s?.question, 15000, "a question");
      report("A question arrived", !!q, q?.question?.message || "");
      if (q) {
        await command("question", { question: q.question.id, action: "accept", content: { colour: "green" } }, null, check.id);
        const answered = await watch.untilItem((i) => i.kind === "text" && /Answer: accept green/.test(i.text || ""), 15000, "the answer");
        report("Answered it (green)", !!answered);
      }
      await waitReady(watch);

      await command("send", { text: "slow", images: [] }, null, check.id);
      const busy = await watch.until("status", (s) => s?.phase === "running", 10000, "working");
      await command("cancel", {}, null, check.id);
      const stopped = await watch.until("status", (s) => s?.phase === "ready", 10000, "stopped");
      report("Stopped a turn", !!busy && !!stopped);
    });
    // A stream that asks for its last item only: the rest are earlier.
    await withSession(check.id, async (watch) => {
      const s = await watch.until("state", () => true, 10000);
      report("Earlier messages on request", watch.count(() => true) === 1 && watch.omitted() > 0,
        s ? watch.count(() => true) + " shown, " + watch.omitted() + " earlier" : "no state");
    }, 1);
  } catch (err) {
    report("Unexpected error", false, String(err && err.message || err));
  } finally {
    const failed = results.filter((r) => !r.ok).length;
    const li = document.createElement("li");
    li.className = failed ? "fail" : "pass";
    li.append(span("mark", failed ? "✕" : "✓"), span("summary", failed ? failed + " failed" : "All passed"),
      span("detail", ((Date.now() - started) / 1000).toFixed(1) + " s · " + deviceName()));
    el.checkResults.append(li);
    post("/api/check", { device: deviceName(), userAgent: navigator.userAgent, results }).catch(() => {});
    checking = false;
  }
}

el.checkRun.addEventListener("click", () => runChecks());

function deviceName() {
  const ua = navigator.userAgent;
  if (/iPhone/.test(ua)) return "iPhone";
  if (/iPad/.test(ua)) return "iPad";
  if (/Android/.test(ua)) return "Android";
  if (/Windows/.test(ua)) return "Windows";
  if (/Macintosh/.test(ua)) return "Mac";
  return "Browser";
}

// A second event stream for the check session, with ways to wait on it.
async function withSession(id, body, limit) {
  const stream = new EventSource("/api/events?session=" + encodeURIComponent(id) + (limit ? "&items=" + limit : ""));
  const items = new Map();
  let status = null, gotState = false, omitted = 0;
  const waiters = new Set();
  const notify = () => { for (const w of [...waiters]) w(); };
  for (const name of ["state", "patch"]) {
    stream.addEventListener(name, (e) => {
      const d = JSON.parse(e.data);
      if (name === "state") { gotState = true; items.clear(); for (const i of d.items) items.set(i.id, i); status = d.status; omitted = d.omitted; }
      else { for (const i of d.upserts) items.set(i.id, i); if (d.status) status = d.status; }
      notify();
    });
  }
  const wait = (test, timeout) => new Promise((resolve) => {
    const check = () => { const v = test(); if (v) { waiters.delete(check); clearTimeout(timer); resolve(v); } };
    const timer = setTimeout(() => { waiters.delete(check); resolve(null); }, timeout);
    waiters.add(check);
    check();
  });
  const seen = new Set();
  const watch = {
    item: (id) => items.get(id),
    count: (test) => [...items.values()].filter(test).length,
    omitted: () => omitted,
    until: (what, test, timeout) => wait(() => (what === "state" ? gotState : test(status)) && { status, permission: status?.permission, question: status?.question }, timeout),
    // An item that wasn't there before this call.
    untilItem: (test, timeout) => {
      const before = new Set(items.keys());
      return wait(() => { for (const [id, i] of items) if (!before.has(id) && !seen.has(id) && test(i)) { seen.add(id); return i; } return null; }, timeout);
    },
  };
  try { await body(watch); } finally { stream.close(); }
}

async function waitReady(watch) { await watch.until("status", (s) => s?.phase === "ready" && !s.permission && !s.question, 15000); }

function loadImage(src) {
  return new Promise((resolve) => { const i = new Image(); i.onload = () => resolve(i.naturalWidth > 0); i.onerror = () => resolve(false); i.src = src; });
}

async function tinyPhoto() {
  const c = document.createElement("canvas");
  c.width = 32; c.height = 32;
  const g = c.getContext("2d");
  g.fillStyle = "#3d8bff"; g.fillRect(0, 0, 32, 32);
  g.fillStyle = "#fff"; g.fillRect(8, 8, 16, 16);
  return { name: "check.png", mimeType: "image/png", data: c.toDataURL("image/png").split(",")[1] };
}

// ---------- Pairing ----------

/// Whether this browser may use the Mac (else the pairing screen is up).
async function checkPaired() {
  try {
    const r = await fetch("/api/info", { cache: "no-store" });
    if (r.status === 401) {
      const info = await r.json().catch(() => ({}));
      showPairing(info.host);
      return false;
    }
    return r.ok;
  } catch {
    return true;   // the Mac's unreachable: not a pairing problem
  }
}

function showPairing(host) {
  if (state.stream) { state.stream.close(); state.stream = null; }
  el.app.classList.add("pairing");
  el.pairPane.hidden = false;
  if (host) { el.pairHost.textContent = host; document.title = "Pair with " + host; }
  if (!el.pairName.value) el.pairName.value = deviceName();
  setTimeout(() => el.pairCode.focus(), 50);
}

el.pairCode.addEventListener("input", () => {
  const digits = el.pairCode.value.replace(/\D/g, "").slice(0, 6);
  el.pairCode.value = digits.length > 3 ? digits.slice(0, 3) + " " + digits.slice(3) : digits;
  el.pairError.textContent = "";
  if (digits.length === 6) pair({ code: digits });
});

el.pairForm.addEventListener("submit", (e) => {
  e.preventDefault();
  pair({ code: el.pairCode.value.replace(/\D/g, "") });
});

let pairing = false;

async function pair(answer) {
  if (pairing) return;
  pairing = true;
  el.pairSubmit.disabled = true;
  el.pairError.textContent = "";
  try {
    const r = await post("/api/pair", { ...answer, name: el.pairName.value.trim() || deviceName() });
    if (r.ok) {
      // Paired: the cookie's set. Start over where the device meant to go.
      location.replace(location.pathname === "/pair" ? "/" : location.pathname);
      return;
    }
    const body = await r.json().catch(() => ({}));
    showPairing();
    el.pairError.textContent = body.error || "The Mac said no (" + r.status + ")";
    el.pairCode.select();
  } catch {
    showPairing();
    el.pairError.textContent = "Couldn’t reach the Mac";
  } finally {
    pairing = false;
    el.pairSubmit.disabled = false;
  }
}

// ---------- Tool calls: a run of them is one quiet line, opening to the calls ----------

const verbWords = {
  run: ["Ran", "Running", "a command", "commands"],
  read: ["Read", "Reading", "a file", "files"],
  edit: ["Edited", "Editing", "a file", "files"],
  search: ["Searched", "Searching", "once", "times"],
  fetch: ["Fetched", "Fetching", "a page", "pages"],
  other: ["Used", "Using", "a tool", "tools"],
};

function toolVerb(kind) {
  switch ((kind || "").toLowerCase()) {
    case "execute": case "bash": case "bashoutput": return "run";
    case "read": case "notebookread": return "read";
    case "edit": case "delete": case "move": case "write": case "multiedit": case "notebookedit": return "edit";
    case "search": case "grep": case "glob": case "ls": return "search";
    case "fetch": case "webfetch": case "websearch": return "fetch";
    default: return "other";
  }
}

// "Ran git status --short", "Ran 2 commands and read a file", "Running …".
function groupSummary(tools, running) {
  const clean = (s) => (s || "").replace(/`/g, "").trim();
  if (tools.length === 1) {
    const t = tools[0], verb = toolVerb(t.kind), w = verbWords[verb];
    const lead = running ? w[1] : w[0];
    const raw = clean(t.input || t.title);
    const first = raw.split("\n")[0];
    switch (verb) {
      case "run": {
        const short = first.length > 48 ? first.slice(0, 45) : first;
        return short ? lead + " " + short + (short !== raw ? "…" : "") : lead + " " + w[2];
      }
      case "read": case "edit": {
        const name = first.split("/").pop();
        return name ? lead + " " + name : lead + " " + w[2];
      }
      case "search": return first ? lead + " for " + (first.length > 40 ? first.slice(0, 37) + "…" : first) : lead;
      case "fetch": { let host = ""; try { host = new URL(first).host; } catch {} return lead + " " + (host || w[2]); }
      default: {
        const title = clean(t.title || t.kind);
        return title.length > 60 ? title.slice(0, 57) + "…" : title;
      }
    }
  }
  const counts = new Map();
  for (const t of tools) { const v = toolVerb(t.kind); counts.set(v, (counts.get(v) || 0) + 1); }
  const phrases = [...counts].map(([verb, n], i) => {
    const w = verbWords[verb], lead = running ? w[1] : w[0];
    const object = n === 1 ? w[2] : verb === "search" ? n + " times" : n + " " + w[3];
    return (i === 0 ? lead : lead.toLowerCase()) + " " + object;
  });
  return listFormat.format(phrases) + (running ? "…" : "");
}
const listFormat = new Intl.ListFormat("en", { type: "conjunction" });

// Before each run of tool calls, its line; the calls show when it's open.
// A line that says the same stays where it is (every patch remade every line
// in the transcript, and each one moved made the whole transcript lay out again).
function groupTools() {
  const old = new Map();
  for (const h of el.transcript.querySelectorAll(":scope > .tool-group")) old.set(h.dataset.group, h);
  const used = new Set();
  let run = [];
  const flush = () => {
    if (!run.length) return;
    const id = run[0].dataset.id;
    const tools = run.map((n) => state.items.get(n.dataset.id)?.tool).filter(Boolean);
    const running = tools.some((t) => t.status === "pending" || t.status === "in_progress");
    const failed = tools.filter((t) => t.status === "failed").length;
    const open = state.openGroups.has(id);
    const key = [open, running, failed, ...tools.map((t) => t.kind + "\u0001" + t.title + "\u0001" + t.status)].join("\u0002");
    const kept = old.get(id);
    if (kept && kept.dataset.key === key) {
      if (kept.nextSibling !== run[0]) el.transcript.insertBefore(kept, run[0]);
      used.add(kept);
      for (const n of run) n.classList.toggle("collapsed", !open);
      run = [];
      return;
    }
    const line = document.createElement("button");
    line.dataset.key = key;
    line.type = "button";
    line.className = "tool-group" + (running ? " running" : "");
    line.dataset.group = id;
    line.title = open ? "Hide the tool calls" : "Show the tool calls";
    line.setAttribute("aria-expanded", open);
    line.textContent = groupSummary(tools, running) + (open ? "  ⌄" : "  ›");
    if (failed) line.append(span("failed", failed === 1 && tools.length === 1 ? "  · failed" : "  · " + failed + " failed"));
    el.transcript.insertBefore(line, run[0]);
    used.add(line);
    for (const n of run) n.classList.toggle("collapsed", !open);
    run = [];
  };
  for (const node of [...el.transcript.children]) {
    if (node.classList.contains("tool-group")) continue;
    if (node.classList.contains("tool")) run.push(node); else flush();
  }
  flush();
  for (const h of old.values()) if (!used.has(h)) h.remove();
}

el.transcript.addEventListener("click", (e) => {
  const more = e.target.closest(".bubble > .more");
  if (more) {
    const id = more.closest(".item").dataset.id;
    const open = !state.openMessages.has(id);
    if (open) state.openMessages.add(id); else state.openMessages.delete(id);
    more.closest(".bubble").classList.toggle("folded", !open);
    more.textContent = open ? "Less" : "More";
    more.title = open ? "Show Less" : "Show All of It";
    return;
  }
  const line = e.target.closest(".tool-group");
  if (!line) return;
  const id = line.dataset.group;
  if (state.openGroups.has(id)) state.openGroups.delete(id); else state.openGroups.add(id);
  groupTools();
});

// ---------- In Sandshell's window: the transcript's own parts ----------

const fileLinks = { byItem: new Map(), asked: new Map(), timers: new Map() };
const ui = {};

function configure(c) {
  state.config = c;
  const root = document.documentElement;
  // Send wears the folder's sidebar color in the window.
  for (const [name, value] of [["--send-accent-fill", c.sendFill], ["--send-accent-ink", c.sendInk]]) {
    if (value) root.style.setProperty(name, value); else root.style.removeProperty(name);
  }
  root.classList.toggle("can-fork", !!c.canFork);
  root.classList.toggle("can-undo", !!c.canUndo);
  root.classList.toggle("can-run", !!c.canRun);
  if (c.replyFont) root.style.setProperty("--reply-font", c.replyFont);
  if (c.messageFont) root.style.setProperty("--message-font", c.messageFont);
  // The app's type scale (Theme.swift's TypeRole), so the page and the
  // window never drift apart.
  for (const [name, size] of Object.entries({ small: c.sizes?.small, ui: c.sizes?.ui, read: c.sizes?.reading })) {
    if (size) root.style.setProperty("--t-" + name, size + "px");
  }
  artboardStrips();
}

// ---------- In Sandshell's window: what a turn drew on its board ----------

// A design session's board put away (config.artboards: its color): after
// each turn that wrote pages on it, a strip of those artboards. The Mac says
// which written files are artboards on this chat's board, and serves their
// pages; a frame's click shows the board, on that artboard.
const strips = { nodes: new Map() };
const boardPage = /\/\.sandshell\/canvas\/[^/]+\/[^/]+\.html?$/i;
const paletteSVG = '<svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M8 2a6 6 0 1 0 0 12c1 0 1.3-.7 1-1.4-.4-.8.1-1.6 1-1.6h1.5A2.5 2.5 0 0 0 14 8.5C14 5 11.3 2 8 2z"/><circle cx="5" cy="7.5" r=".8"/><circle cx="7.3" cy="4.8" r=".8"/><circle cx="10.5" cy="5.4" r=".8"/></svg>';

// Each turn (from one of your messages to the next) that wrote board pages:
// its first and last items, the pages, and how many writes (a rewrite redraws).
function turnsWithArtboards() {
  const turns = [];
  let turn = null;
  for (const id of state.order) {
    const item = state.items.get(id);
    if (!item) continue;
    if (item.kind === "user" || !turn) { turn = { first: id, last: id, paths: [], writes: 0 }; turns.push(turn); }
    turn.last = id;
    for (const d of item.tool?.diffs || []) {
      if (!boardPage.test(d.path || "")) continue;
      turn.writes++;
      if (!turn.paths.includes(d.path)) turn.paths.push(d.path);
    }
  }
  return turns.filter((t) => t.paths.length);
}

function artboardStrips() {
  const want = new Set();
  if (inWindow && state.config?.artboards) {
    for (const t of turnsWithArtboards()) {
      const key = t.first + "|" + t.writes + "|" + t.paths.join("|");
      want.add(key);
      let node = strips.nodes.get(key);
      if (!node) { node = buildStrip(t.paths); strips.nodes.set(key, node); }
      node.style.setProperty("--strip", state.config.artboards);
      const after = state.nodes.get(t.last);
      // Moving a strip reloads its pages: only when it's out of place.
      if (after && after.isConnected && after.nextSibling !== node) after.after(node);
    }
  }
  for (const [key, node] of strips.nodes) if (!want.has(key)) { node.remove(); strips.nodes.delete(key); }
}

function buildStrip(paths) {
  const box = document.createElement("div");
  box.className = "artboard-strip";
  box.hidden = true;   // until the Mac says these are artboards
  const head = document.createElement("div");
  head.className = "head";
  const mark = document.createElement("span");
  mark.className = "mark";
  mark.innerHTML = paletteSVG;
  const title = span("title", "Board");
  const count = span("count", "");
  const show = actionButton("show", "Show Board ›", "Show the board beside this chat");
  show.addEventListener("click", () => tellMac("showArtboard", {}));
  head.append(mark, title, count, show);
  const frames = document.createElement("div");
  frames.className = "frames";
  box.append(head, frames);
  tellMac("artboards", { paths }).then((r) => {
    let list = [];
    try { list = JSON.parse(r.body).artboards || []; } catch { return; }
    if (!list.length) return;
    title.textContent = list[0].boardTitle || "Board";
    count.textContent = list.length + (list.length === 1 ? " artboard" : " artboards");
    for (const a of list.slice(0, 8)) frames.append(artboardFrame(a));
    box.hidden = false;
  }).catch(() => {});
  return box;
}

// One artboard, its page drawn small (scaled from its own size), and its title.
function artboardFrame(a) {
  const width = 168, scale = width / Math.max(a.width, 1);
  const b = document.createElement("button");
  b.type = "button";
  b.className = "frame";
  b.title = "Show “" + a.title + "” on the board";
  const view = document.createElement("div");
  view.className = "view";
  view.style.width = width + "px";
  view.style.height = Math.min(Math.round(a.height * scale), 140) + "px";
  const page = document.createElement("iframe");
  page.src = "/board/" + encodeURIComponent(a.board) + "/" + a.file.split("/").map(encodeURIComponent).join("/");
  page.loading = "lazy";
  page.tabIndex = -1;
  page.setAttribute("sandbox", "allow-scripts");
  page.setAttribute("aria-hidden", "true");
  page.style.width = a.width + "px";
  page.style.height = a.height + "px";
  page.style.transform = "scale(" + scale + ")";
  view.append(page);
  b.append(view, span("name", a.title));
  b.addEventListener("click", () => tellMac("showArtboard", { id: a.id }));
  return b;
}

// The Mac's own window (WKWebView): a message to it. Not `post`, the HTTP one:
// a second top-level function of one name replaces the first everywhere.
// ---------- A picture, large ----------

// Clicked in the chat: in Sandshell's window the Mac shows it over the whole
// window (an image it has: the page's address names it); anywhere else, or one
// not sent yet, the page shows it over itself. Esc, ✕ or a click beside it closes.
function openPicture(img) {
  const src = img.currentSrc || img.src;
  const named = /\/api\/sessions\/[^/]+\/images\/([^/]+)\/(\d+)$/.exec(new URL(src, location.href).pathname);
  if (inWindow && named) { tellMac("showImage", { item: decodeURIComponent(named[1]), index: +named[2] }); return; }
  closePicture();
  const box = document.createElement("div");
  box.className = "lightbox";
  box.setAttribute("role", "dialog");
  box.setAttribute("aria-modal", "true");
  box.setAttribute("aria-label", img.alt || "Picture");
  const large = new Image();
  large.src = src;
  large.alt = img.alt || "";
  const close = actionButton("lightbox-close", "✕", "Close (Esc)");
  close.addEventListener("click", closePicture);
  box.addEventListener("click", (e) => { if (e.target === box) closePicture(); });
  box.append(large, close);
  document.body.append(box);
  ui.picture = box;
  close.focus();
}

function closePicture() {
  ui.picture?.remove();
  ui.picture = null;
}

addEventListener("keydown", (e) => {
  if (e.key === "Escape" && ui.picture) { e.preventDefault(); e.stopPropagation(); closePicture(); }
}, true);

function tellMac(name, fields) {
  return native.postMessage({ name, body: JSON.stringify(fields ?? {}) });
}

function actionButton(cls, label, title) {
  const b = document.createElement("button");
  b.type = "button";
  b.className = cls;
  b.textContent = label;
  if (title) b.title = title;
  return b;
}

// A command you can run from the composer (`!…` in the sandbox, `&…` on the
// Mac): one line, the sigil, then something (ChatSession.localCommand).
function isCommand(text) {
  return /^[!&]\s*\S/.test(text.trim()) && !text.trim().includes("\n");
}

// On a device: Copy on a reply, on your message and on a code block, onto the
// device's clipboard. (Fork, Run and Undo are the window's.)
function addCopy(item, div) {
  if (item.kind === "text" || (item.kind === "user" && item.text)) {
    const bar = document.createElement("div");
    bar.className = "actions";
    bar.append(actionButton("act-copy", "Copy", item.kind === "text" ? "Copy Reply" : "Copy Message"));
    div.append(bar);
  }
  for (const pre of div.querySelectorAll(".text pre, .item.text > pre")) {
    const wrap = document.createElement("div");
    wrap.className = "code";
    pre.replaceWith(wrap);
    wrap.append(pre, actionButton("copy-code", "Copy", "Copy Code"));
  }
}

async function onCopyClick(e) {
  const target = e.target.closest(".act-copy, .copy-code");
  if (!target) return;
  const item = state.items.get(target.closest(".item")?.dataset.id);
  const text = target.matches(".copy-code") ? target.closest(".code").querySelector("pre").textContent : item?.text;
  if (!text) return;
  copied(target, await copyText(text) ? "Copied" : "Couldn’t copy");
}

// Copy and Fork on a reply, Copy on your message, Copy on a code block,
// Copy and Run on a command; Undo on a turn's changes; file paths that exist
// on the Mac become links.
function decorate(item, div) {
  if (item.kind === "text" || (item.kind === "user" && item.text)) {
    const bar = document.createElement("div");
    bar.className = "actions";
    bar.append(actionButton("act-copy", "Copy", item.kind === "text" ? "Copy Reply" : "Copy Message"));
    if (item.kind === "text") bar.append(actionButton("act-fork", "Fork", "Fork to New Chat"));
    div.append(bar);
  }
  for (const pre of div.querySelectorAll(".text pre, .item.text > pre")) {
    const wrap = document.createElement("div");
    wrap.className = "code";
    pre.replaceWith(wrap);
    const copy = actionButton("copy-code", "Copy", "Copy Code");
    if (isCommand(pre.textContent)) {
      const bar = document.createElement("span");
      bar.className = "code-actions";
      bar.append(runButton(), copy);
      wrap.append(pre, bar);
    } else {
      wrap.append(pre, copy);
    }
  }
  if (item.kind === "text") {
    for (const code of div.querySelectorAll("code")) {
      if (code.closest("pre, .cmd, a") || !isCommand(code.textContent)) continue;
      const wrap = document.createElement("span");
      wrap.className = "cmd";
      code.replaceWith(wrap);
      const bar = document.createElement("span");
      bar.className = "cmd-actions";
      bar.append(actionButton("copy-cmd", "Copy", "Copy the Command"), runButton());
      wrap.append(code, bar);
    }
  }
  if (item.kind === "changes" && item.turn && !item.restored) {
    const undo = actionButton("act-undo", "Undo", "Put these files back as they were before this turn");
    undo.dataset.turn = item.turn;
    div.append(" ", undo);
  }
  if (["text", "user", "thought", "notice", "tool", "changes"].includes(item.kind)) linkFiles(item.id, div);
}

function runButton() {
  return actionButton("run-cmd", "Run", "Copy it, and put it in the message field: press Return to run it");
}

// What an item shows, without its buttons.
function shownText(node) {
  const copy = node.cloneNode(true);
  for (const b of copy.querySelectorAll(".actions, button")) b.remove();
  return copy;
}

// The Mac finds the paths that name files (it can look on disk); the page
// links them. Known links go on at once (a streaming reply re-renders), and
// the Mac is asked again once the text settles.
function linkFiles(id, node) {
  const known = fileLinks.byItem.get(id);
  if (known?.length) wrapFileLinks(node, known);
  clearTimeout(fileLinks.timers.get(id));
  fileLinks.timers.set(id, setTimeout(() => askFileLinks(id), known ? 400 : 120));
}

async function askFileLinks(id) {
  fileLinks.timers.delete(id);
  const node = state.nodes.get(id);
  if (!node || !node.isConnected) return;
  const text = shownText(node).textContent;
  if (!text.trim() || fileLinks.asked.get(id) === text) return;
  fileLinks.asked.set(id, text);
  const code = [...node.querySelectorAll("code")].filter((c) => !c.closest("pre")).map((c) => c.textContent);
  let links;
  try { links = JSON.parse((await tellMac("fileLinks", { text, code })).body).links || []; } catch { return; }
  fileLinks.byItem.set(id, links);
  const now = state.nodes.get(id);
  if (now && links.length) wrapFileLinks(now, links);
}

function wrapFileLinks(node, links) {
  const byText = new Map(links.map((l) => [l.text, l]));
  const alternatives = [...byText.keys()].sort((a, b) => b.length - a.length)
    .map((t) => t.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
  if (!alternatives.length) return;
  const re = new RegExp("(?<![\\w/.~-])(" + alternatives.join("|") + ")(?![\\w/@+-])", "g");
  const walker = document.createTreeWalker(node, NodeFilter.SHOW_TEXT, {
    acceptNode: (n) => n.parentElement?.closest("a, button, .actions") ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT,
  });
  const texts = [];
  while (walker.nextNode()) texts.push(walker.currentNode);
  for (const t of texts) {
    const s = t.nodeValue;
    re.lastIndex = 0;
    let m, last = 0;
    const frag = document.createDocumentFragment();
    while ((m = re.exec(s))) {
      const link = byText.get(m[1]);
      frag.append(s.slice(last, m.index));
      const a = document.createElement("a");
      a.className = "file";
      a.href = "#";
      a.dataset.path = link.path;
      if (link.line != null) a.dataset.line = link.line;
      a.title = link.path + (link.line != null ? ":" + link.line : "");
      a.textContent = m[1];
      frag.append(a);
      last = m.index + m[1].length;
    }
    if (last) { frag.append(s.slice(last)); t.replaceWith(frag); }
  }
}

// The command a Copy or Run button belongs to (an inline one, or a block).
function commandText(button) {
  const holder = button.closest(".cmd, .code");
  return (holder.querySelector(":scope > code, :scope > pre")?.textContent || "").trim();
}

function copied(b, says = "Copied") {
  if (b.classList.contains("done")) return;
  const was = b.textContent;
  b.textContent = says;
  b.classList.add("done");
  setTimeout(() => { b.textContent = was; b.classList.remove("done"); }, 1200);
}

function onTranscriptClick(e) {
  const picture = e.target.closest("img");
  if (picture && el.transcript.contains(picture) && !picture.closest("a, button, .artboard-strip")) {
    e.preventDefault();
    openPicture(picture);
    return;
  }
  const target = e.target.closest("a, button");
  if (!target || !el.transcript.contains(target)) return;
  const node = target.closest(".item");
  const item = node && state.items.get(node.dataset.id);
  if (target.matches("a.file")) {
    e.preventDefault();
    tellMac("openFile", { path: target.dataset.path, line: target.dataset.line ? +target.dataset.line : null });
  } else if (target.matches("a.canvas-link")) {
    e.preventDefault();
    tellMac("showCanvas", { board: target.dataset.board, id: target.dataset.id });
  } else if (target.matches("a[href]")) {
    e.preventDefault();
    tellMac("openURL", { url: target.href });
  } else if (target.matches(".act-copy") && item) {
    const html = shownText(node);
    tellMac("copy", { text: item.text || "", html: item.kind === "text" ? html.innerHTML : "" });
    copied(target);
  } else if (target.matches(".act-fork") && item) {
    tellMac("fork", { text: item.text || "" });
  } else if (target.matches(".copy-code")) {
    tellMac("copy", { text: target.closest(".code").querySelector("pre").textContent });
    copied(target);
  } else if (target.matches(".copy-cmd")) {
    tellMac("copy", { text: commandText(target) });
    copied(target);
  } else if (target.matches(".run-cmd")) {
    if (transcriptOnly) tellMac("runCommand", { text: commandText(target) });
    else {
      // The page's own message box: over what was there (⌘Z brings it back).
      tellMac("copy", { text: commandText(target) });
      typeText(commandText(target), 0, el.input.value.length);
    }
  } else if (target.matches(".act-undo")) {
    tellMac("undo", { turn: target.dataset.turn });
  }
}

// Find in this chat (⌘F, ⌘G, ⇧⌘G, ⌘E come from the window): a bar at the top,
// every match marked, the one you're at in a stronger color. The keyboard
// stays in its field, so you can go on typing. What's searched is what was
// said, folded parts too (going to a match unfolds it), and the tool calls
// that are open.
function find(action) {
  const f = ui.find ||= findBar();
  if (action === "hide") return hideFind();
  if (action === "selection") {   // Use Selection for Find: ⌘G goes to the next one
    const text = getSelection().toString().trim();
    if (text) { f.input.value = text; f.at = null; refreshFind(); }
    return;
  }
  const opening = !f.bar.classList.contains("shown");
  if (opening) {
    f.back = document.activeElement;
    f.bar.classList.add("shown");
    f.watch.observe(el.transcript, { childList: true, subtree: true, characterData: true });
    f.at = null;
  }
  if (action === "show" || opening) { f.input.focus(); f.input.select(); }
  // Finding searches the whole chat: its earlier messages too, if the page
  // hasn't them. All of it is drawn afresh then, and the match shown again.
  if (state.omitted > 0 && !f.waiting) {
    f.waiting = true;
    native?.postMessage({ name: "showEarlier" });
  }
  if (action === "show" || opening) { refreshFind(); if (f.input.value) goToMatch(f.index); return; }
  if (!f.matches.length) return;
  const step = action === "previous" ? -1 : 1;
  goToMatch((f.index + step + f.matches.length) % f.matches.length);
}

function findBar() {
  const bar = document.createElement("div");
  bar.id = "find";
  bar.setAttribute("role", "search");
  const input = document.createElement("input");
  input.type = "text";
  input.placeholder = "Find in Chat";
  input.spellcheck = false;
  input.setAttribute("autocorrect", "off");
  input.setAttribute("aria-label", "Find in the conversation");
  const count = document.createElement("span");
  count.className = "count";
  count.setAttribute("aria-live", "polite");
  const prev = actionButton("prev", "‹", "Previous (⇧⌘G)");
  const next = actionButton("next", "›", "Next (⌘G)");
  const done = actionButton("done", "Done", "Close (Esc)");
  bar.append(input, count, prev, next, done);
  document.body.append(bar);
  bar.addEventListener("keydown", (e) => {
    if (e.isComposing) return;
    if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); find("hide"); }
    else if (e.key === "Enter" && e.target === input) { e.preventDefault(); find(e.shiftKey ? "previous" : "next"); }
  });
  input.addEventListener("input", () => { refreshFind(); goToMatch(ui.find.index); });
  for (const b of [prev, next, done]) b.addEventListener("mousedown", (e) => e.preventDefault());   // the field keeps the keyboard
  prev.addEventListener("click", () => find("previous"));
  next.addEventListener("click", () => find("next"));
  done.addEventListener("click", () => find("hide"));
  // The chat goes on while the bar is open: what's marked follows it.
  let timer = null;
  const watch = new MutationObserver(() => {
    timer ||= setTimeout(() => {
      timer = null;
      const f = ui.find;
      if (!f.bar.classList.contains("shown")) return;
      const again = f.waiting && !state.omitted;
      if (again) f.waiting = false;
      refreshFind();
      if (again && f.input.value) goToMatch(f.index);
    }, 120);
  });
  return { bar, input, count, watch, matches: [], index: -1, at: null, waiting: false, back: null };
}

function hideFind() {
  const f = ui.find;
  if (!f.bar.classList.contains("shown")) return;
  f.bar.classList.remove("shown");
  f.watch.disconnect();
  f.waiting = false;
  f.matches = [];
  CSS.highlights.delete("find");
  CSS.highlights.delete("find-here");
  // The keyboard goes back to where it was: in the page, or in the window.
  f.input.blur();
  if (f.back?.isConnected && f.back !== document.body) f.back.focus({ preventScroll: true });
  native?.postMessage({ name: "findDone" });
}

// An item's text as it's searched: its text nodes, and where each starts.
// Words styled apart ("The **answer**") read on; blocks don't run together.
function findText(node) {
  const nodes = [];
  let text = "", block = null;
  const walker = document.createTreeWalker(node, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
    acceptNode(n) {
      if (n.nodeType === Node.TEXT_NODE) return NodeFilter.FILTER_ACCEPT;
      if (n.matches("button, .actions, .code-actions, .copy-code, .cmd-actions, style, script")) return NodeFilter.FILTER_REJECT;
      // A closed tool call's input and output: only its title shows.
      if (n.matches(".tool details:not([open]) > .body")) return NodeFilter.FILTER_REJECT;
      return NodeFilter.FILTER_SKIP;
    },
  });
  let n;
  while ((n = walker.nextNode())) {
    const within = n.parentElement.closest("p, li, pre, td, th, h1, h2, h3, h4, h5, h6, blockquote, summary, div, .diff > *");
    if (block && within !== block) text += "\u0000";
    block = within;
    nodes.push({ node: n, start: text.length });
    text += n.data;
  }
  return { text, nodes };
}

// Every match, in order, and which one you're at: the one you were at, or the
// first from there on; to start with, the first from the top of what shows.
function refreshFind() {
  const f = ui.find;
  const wanted = f.input.value.trim();
  f.matches = [];
  if (wanted) {
    // Upper or lower case, and however a line of it is broken.
    const pattern = new RegExp(wanted.replace(/[.*+?^${}()|[\]\\\/]/g, "\\$&").replace(/\s+/g, "\\s+"), "giu");
    const items = [...el.transcript.children].filter((n) => n.matches(".item:not(.collapsed, .omitted)"));
    for (const [order, item] of items.entries()) {
      const { text, nodes } = findText(item);
      let i = 0;
      for (const m of text.matchAll(pattern)) {
        const end = m.index + m[0].length;
        while (i + 1 < nodes.length && nodes[i + 1].start <= m.index) i++;
        let j = i;
        while (j + 1 < nodes.length && nodes[j + 1].start < end) j++;
        const range = document.createRange();
        range.setStart(nodes[i].node, m.index - nodes[i].start);
        range.setEnd(nodes[j].node, end - nodes[j].start);
        f.matches.push({ range, order, id: item.dataset.id, start: m.index });
      }
    }
  }
  f.index = matchToStartAt(f);
  CSS.highlights.set("find", new Highlight(...f.matches.map((m) => m.range)));
  showFindPlace();
}

function matchToStartAt(f) {
  if (!f.matches.length) return -1;
  let from = -1;
  if (f.at) {
    const node = state.nodes.get(f.at.id);
    const order = [...el.transcript.children].filter((n) => n.matches(".item:not(.collapsed, .omitted)")).indexOf(node);
    if (order >= 0) from = f.matches.findIndex((m) => m.order > order || (m.order === order && m.start >= f.at.start));
  } else {
    const top = el.transcript.getBoundingClientRect().top;
    // One folded away has no place of its own: its item's.
    from = f.matches.findIndex((m) => matchRect(m).bottom > top);
    // Nothing from here to the end: the nearest one above.
    if (from < 0) from = f.matches.length - 1;
  }
  return Math.max(from, 0);
}

function matchRect(m) {
  const r = m.range.getBoundingClientRect();
  return r.height ? r : state.nodes.get(m.id)?.getBoundingClientRect() || r;
}

function showFindPlace() {
  const f = ui.find;
  const here = f.matches[f.index];
  const mark = new Highlight(...(here ? [here.range] : []));
  mark.priority = 1;
  CSS.highlights.set("find-here", mark);
  const typed = f.input.value.trim();
  f.count.textContent = here ? (f.index + 1) + " of " + f.matches.length : typed ? "Not found" : "";
  f.count.classList.toggle("none", !here && !!typed);
}

// Go to a match: unfold what hides it, and bring it into view if it isn't.
function goToMatch(index) {
  const f = ui.find;
  f.index = index;
  showFindPlace();
  const m = f.matches[index];
  if (!m) return;
  f.at = { id: m.id, start: m.start };
  const around = m.range.startContainer.parentElement;
  const folded = around.closest("details:not([open])");
  if (folded && !around.closest("summary")) folded.open = true;
  around.closest(".bubble.folded")?.querySelector(":scope > .more")?.click();
  const pre = around.closest("pre");
  let r = m.range.getBoundingClientRect();
  if (pre) {
    const box = pre.getBoundingClientRect();
    if (r.left < box.left || r.right > box.right) pre.scrollLeft += r.left - box.left - box.width / 3;
  }
  const t = el.transcript, box = t.getBoundingClientRect();
  r = m.range.getBoundingClientRect();
  // Clear of the bar, and of what lies over the transcript's end.
  const above = Math.max(box.top, f.bar.getBoundingClientRect().bottom) + 8;
  if (r.top < above || r.bottom > box.bottom - 24) {
    t.scrollTop += r.top - box.top - box.height / 3;
    pinned = nearBottom();
  }
}

// A selection made in a code block ends at its text. A triple-click there
// selects the line with its newline and runs on past the block (into its Copy
// button), and WebKit then paints the selection down to the block's bottom
// edge and across to its right one; a drag past the end does the same.
function trimCodeSelection(e) {
  const pre = e.target instanceof Element ? e.target.closest("pre") : null;
  const sel = getSelection();
  if (!pre || !sel.rangeCount) return;
  const r = sel.getRangeAt(0);
  if (!pre.contains(r.startContainer) || pre.contains(r.endContainer)
      && !(r.endContainer === pre && r.endOffset === pre.childNodes.length)) return;
  // Past the block's end: only a triple-click, or a drag into the block's own Copy.
  if (e.detail < 3 && !pre.parentElement.contains(r.endContainer)) return;
  const inside = document.createRange();
  inside.setStart(r.startContainer, r.startOffset);
  inside.setEnd(pre, pre.childNodes.length);
  const end = textPoint(pre, inside, inside.toString().replace(/\n+$/, "").length);
  if (end) sel.setBaseAndExtent(r.startContainer, r.startOffset, end[0], end[1]);
}

// The text node and offset `count` characters after `range`'s start, in `root`.
function textPoint(root, range, count) {
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  let node, started = false;
  while ((node = walker.nextNode())) {
    let from = 0;
    if (!started) {
      if (node === range.startContainer) from = range.startOffset;
      else if (!range.intersectsNode(node)) continue;
      started = true;
    }
    if (count <= node.data.length - from) return [node, from + count];
    count -= node.data.length - from;
  }
  return null;
}

function setUpTranscript() {
  el.transcript.addEventListener("click", onTranscriptClick);
  el.transcript.addEventListener("mouseup", trimCodeSelection);
  window.sandshellFind = find;
  ui.jump = actionButton("jump", "↓", "Jump to the Newest");
  ui.jump.hidden = true;
  ui.jump.addEventListener("click", () => scrollToBottom());
  document.body.append(ui.jump);
  el.transcript.addEventListener("scroll", () => { ui.jump.hidden = nearBottom(); }, { passive: true });
}

// ---------- Start ----------

// At the end, the transcript stays at the end: when the window (or phone)
// changes size, and when what's in it grows after it's drawn — a pasted
// image loading, a long message unfolding, a reply streaming in. Scrolling
// up lets go; scrolling back to the end takes hold again.
// Only a scroll of the reader's lets go: one the page's own height caused (a
// message swapped for the Mac's, an image arriving mid-layout) moves the end,
// and taking that for scrolling up left the end a variable way off.
let pinned = true;
let lastHeight = 0;
let lastInput = 0;
for (const type of ["wheel", "touchmove", "mousedown", "keydown"]) {
  addEventListener(type, () => { lastInput = Date.now(); }, { passive: true, capture: true });
}
el.transcript.addEventListener("scroll", () => {
  const t = el.transcript;
  const grew = t.scrollHeight !== lastHeight;
  lastHeight = t.scrollHeight;
  if (nearBottom()) pinned = true;
  else if (!grew || Date.now() - lastInput < 500) pinned = false;
}, { passive: true });
function keepAtEnd() { if (pinned) el.transcript.scrollTop = el.transcript.scrollHeight; }
new ResizeObserver(keepAtEnd).observe(el.transcript);
// A picture loading anywhere in it (your message's, before the Mac has it, too).
el.transcript.addEventListener("load", keepAtEnd, true);

(async () => {
  if (inWindow) setUpTranscript();
  if (native) { route(); return; }
  el.transcript.addEventListener("click", onCopyClick);
  // A pairing link (QR code, AirDrop): /#<secret> (/pair#<secret> before 0.2.63).
  if ((location.pathname === "/" || location.pathname === "/pair") && location.hash.length > 1) {
    const secret = decodeURIComponent(location.hash.slice(1));
    history.replaceState(null, "", "/");   // the address, and no secret in history
    el.pairName.value = deviceName();
    await pair({ secret });
    return;
  }
  if (await checkPaired()) {
    if (location.pathname === "/pair") history.replaceState(null, "", "/");
    route();
  }
})();
