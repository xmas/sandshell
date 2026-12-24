import Foundation

/// The scripts a browser runs in its pages. They live in a world of their own
/// (`BrowserPage.world`), so a page never sees them, and answer in JSON. Real
/// clicks and keys come from the Mac (`BrowserPage`); these find what to aim at.
/// (What counts as clickable and how it's named come from Workbench, MIT,
/// © 2026 Matt Birchler.)
enum BrowserScripts {
    /// The longest outline handed back unless all of it is asked for.
    static let outlineLimit = 8000
    /// Starts a line that stands for a frame, whose own outline goes there.
    static let frameMark = "\u{1}frame:"

    /// In every frame as it starts: names the frame, and has its parent note
    /// which element holds it, so a frame from another site can be read and
    /// clicked like the rest.
    static let frame = #"""
    (() => {
      if (window.__sandshell) return;
      const id = Array.from(crypto.getRandomValues(new Uint8Array(12)), b => b.toString(16).padStart(2, "0")).join("");
      const kids = new Map();
      const post = body => { try { window.webkit.messageHandlers.sandshellFrame.postMessage(body); } catch (e) {} };
      const frames = root => {
        const found = [...root.querySelectorAll("iframe, frame")];
        for (const el of root.querySelectorAll("*")) if (el.shadowRoot) found.push(...frames(el.shadowRoot));
        return found;
      };
      window.__sandshell = { id, kids, refs: new Map(), last: null, noMenuUntil: 0 };
      // An agent's right-click reaches the page, but opens no menu of WebKit's:
      // that's the Mac's own, and would hold the app until someone chose.
      window.addEventListener("contextmenu", event => {
        if (event.isTrusted && Date.now() < window.__sandshell.noMenuUntil) event.preventDefault();
      }, true);
      window.addEventListener("message", event => {
        const child = event.data && typeof event.data === "object" && event.data.__sandshellFrame;
        if (typeof child !== "string") return;
        event.stopImmediatePropagation();
        const holder = frames(document).find(el => el.contentWindow === event.source);
        if (holder) { kids.set(child, holder); post({ child, parent: id }); }
      }, true);
      post({ frame: id });
      if (window !== window.top) {
        const hello = () => window.parent.postMessage({ __sandshellFrame: id }, "*");
        hello();
        window.addEventListener("load", hello);
      }
    })();
    """#

    /// Before an agent's right-click in this frame.
    static let holdMenu = #"""
    window.__sandshell.noMenuUntil = Date.now() + 2000;
    return "true";
    """#

    /// In every page as it starts, in the page's own world: what it logs, the
    /// errors nothing caught, and the requests its scripts make.
    static let console = #"""
    (() => {
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.sandshellConsole;
      if (!handler) return;
      const send = handler.postMessage.bind(handler);
      const post = (level, text) => { try { send({ level, text: String(text).slice(0, 2000) }); } catch (e) {} };
      const show = value => {
        if (typeof value === "string") return value;
        if (value instanceof Error) return (value.name || "Error") + ": " + value.message;
        if (value instanceof Element) return "<" + value.tagName.toLowerCase() + (value.id ? "#" + value.id : "") + ">";
        try { const text = JSON.stringify(value); if (text !== undefined) return text; } catch (e) {}
        return String(value);
      };
      const place = (file, line) => file ? " (" + String(file).split(/[?#]/)[0].split("/").pop() + (line ? ":" + line : "") + ")" : "";
      for (const level of ["log", "info", "debug", "warn", "error"]) {
        const original = console[level];
        console[level] = function (...args) { post(level, args.map(show).join(" ")); return original.apply(console, args); };
      }
      window.addEventListener("error", event => {
        const el = event.target;
        if (el && el !== window && el.tagName) post("error", "Couldn't load " + (el.src || el.href || el.tagName.toLowerCase()));
        else post("error", (event.error ? show(event.error) : event.message) + place(event.filename, event.lineno));
      }, true);
      window.addEventListener("unhandledrejection", event => post("error", "Unhandled promise rejection: " + show(event.reason)));
      const asked = (method, url, status, began) => post("network", (method || "GET").toUpperCase() + " " + new URL(url, location.href).href
        + " -> " + status + " (" + Math.round(performance.now() - began) + " ms)");
      const fetched = window.fetch;
      if (fetched) window.fetch = function (input, init) {
        const began = performance.now(), method = (init && init.method) || (input && input.method), url = (input && input.url) || input;
        const going = fetched.apply(this, arguments);
        going.then(r => asked(method, url, r.status, began), e => asked(method, url, "failed: " + show(e), began)).catch(() => {});
        return going;
      };
      const open = XMLHttpRequest.prototype.open, sendXHR = XMLHttpRequest.prototype.send, about = new WeakMap();
      XMLHttpRequest.prototype.open = function (method, url) { about.set(this, { method, url }); return open.apply(this, arguments); };
      XMLHttpRequest.prototype.send = function () {
        const it = about.get(this), began = performance.now();
        if (it) this.addEventListener("loadend", () => { try { asked(it.method, it.url, this.status || "failed", began); } catch (e) {} });
        return sendXHR.apply(this, arguments);
      };
    })();
    """#

    /// What the outline and the actions share.
    private static let library = #"""
    const S = window.__sandshell;
    const SKIP = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "SVG", "HEAD", "META", "LINK", "CANVAS", "VIDEO", "AUDIO", "OBJECT"]);
    const BLOCK = new Set(["P", "DIV", "SECTION", "ARTICLE", "MAIN", "HEADER", "FOOTER", "NAV", "ASIDE", "UL", "OL", "LI", "TABLE", "TR", "FORM",
      "FIELDSET", "BLOCKQUOTE", "PRE", "DL", "DT", "DD", "FIGURE", "FIGCAPTION", "DETAILS", "DIALOG", "LABEL", "BR", "HR"]);
    const ROLES = new Set(["button", "link", "checkbox", "radio", "tab", "menuitem", "switch", "option", "combobox", "textbox", "searchbox"]);
    const clean = text => (text || "").replace(/\s+/g, " ").trim();
    const short = (text, max) => { text = clean(text); return text.length > max ? text.slice(0, max - 1) + "…" : text; };
    const up = el => el.parentElement || (el.getRootNode() instanceof ShadowRoot ? el.getRootNode().host : null);
    function hidden(el) {
      if (el.hidden) return true;
      const style = getComputedStyle(el);
      return style.display === "none" || style.visibility === "hidden";
    }
    function visible(el) { for (let e = el; e; e = up(e)) if (hidden(e)) return false; return true; }
    function kind(el) {
      const tag = el.tagName, role = el.getAttribute("role");
      if (tag === "A" && el.hasAttribute("href")) return "link";
      if (tag === "BUTTON" || (tag === "INPUT" && ["button", "submit", "reset", "image"].includes(el.type))) return "button";
      if (tag === "INPUT") return el.type === "hidden" ? null : ["checkbox", "radio", "file"].includes(el.type) ? el.type : "field";
      if (tag === "TEXTAREA" || (el.isContentEditable && !(el.parentElement && el.parentElement.isContentEditable))) return "field";
      if (tag === "SELECT") return "menu";
      if (tag === "SUMMARY") return "button";
      if (role && ROLES.has(role)) return ["textbox", "searchbox", "combobox"].includes(role) ? "field" : role;
      if (el.hasAttribute("onclick") || (el.tabIndex >= 0 && tag !== "BODY" && tag !== "IFRAME" && getComputedStyle(el).cursor === "pointer")) return "button";
      return null;
    }
    function name(el) {
      const by = el.getAttribute("aria-labelledby");
      const labelled = by && by.split(/\s+/).map(id => { const e = document.getElementById(id); return e ? e.textContent : ""; }).join(" ");
      const label = el.labels && el.labels.length ? el.labels[0].textContent : "";
      const image = el.querySelector("img[alt]");
      const field = ["INPUT", "TEXTAREA", "SELECT"].includes(el.tagName);
      return short(el.getAttribute("aria-label") || labelled || label || (field ? "" : el.innerText) || el.getAttribute("placeholder")
        || el.getAttribute("title") || (["button", "submit", "reset"].includes(el.type) && el.value) || (image && image.alt) || el.getAttribute("name") || "", 80);
    }
    const say = el => (kind(el) || el.tagName.toLowerCase()) + (name(el) ? " " + JSON.stringify(name(el)) : "");
    const secret = el => el.tagName === "INPUT" && (el.type === "password" || /password|one-time-code|cc-/i.test(el.getAttribute("autocomplete") || ""));
    function everything(root) {
      const found = [];
      for (const el of root.querySelectorAll("*")) { found.push(el); if (el.shadowRoot) found.push(...everything(el.shadowRoot)); }
      return found;
    }
    """#

    /// The page as lines, numbering from `start`. Returns an `Outline`.
    static let outline = library + #"""
    const lines = [];
    let buffer = "", count = start;
    S.refs.clear();
    const flush = () => { const text = clean(buffer); if (text) lines.push(text); buffer = ""; };
    function describe(el, what) {
      count += 1;
      S.refs.set(count, el);
      let line = "[" + count + "] " + what;
      const label = name(el);
      if (label) line += " " + JSON.stringify(label);
      if (what === "field") {
        const type = el.tagName === "INPUT" ? el.type : "text";
        if (secret(el)) line += " (secret: the user fills this in)";
        else {
          if (type !== "text") line += " (" + type + ")";
          const value = el.isContentEditable ? el.innerText : el.value;
          if (clean(value)) line += " = " + JSON.stringify(short(value, 80));
        }
      }
      if (what === "menu") {
        const picked = el.selectedOptions && el.selectedOptions[0];
        if (picked) line += " = " + JSON.stringify(short(picked.textContent, 60));
        const others = Array.from(el.options || []).filter(o => o !== picked).slice(0, 12).map(o => short(o.textContent, 40));
        if (others.length) line += " (also: " + others.join(", ") + ")";
      }
      if (["checkbox", "radio", "switch"].includes(what)) line += (el.checked || el.getAttribute("aria-checked") === "true") ? " (on)" : " (off)";
      if (what === "link") {
        const href = el.getAttribute("href") || "";
        if (href && href !== "#" && !href.startsWith("javascript:")) line += " -> " + short(href, 100);
      }
      if (el.disabled || el.getAttribute("aria-disabled") === "true") line += " (disabled)";
      return line;
    }
    function walk(node) {
      if (node.nodeType === Node.TEXT_NODE) { buffer += node.textContent; return; }
      if (node.nodeType !== Node.ELEMENT_NODE) return;
      const el = node, tag = el.tagName.toUpperCase();
      if (SKIP.has(tag) || hidden(el) || el.getAttribute("aria-hidden") === "true") return;
      if (tag === "IFRAME" || tag === "FRAME") {
        for (const [child, holder] of S.kids) if (holder === el) { flush(); lines.push(mark + child); }
        return;
      }
      const what = kind(el);
      if (what) { flush(); lines.push(describe(el, what)); return; }
      if (tag === "IMG") { const alt = clean(el.alt); if (alt) buffer += " [image: " + alt + "] "; return; }
      const heading = /^H[1-6]$/.test(tag);
      const block = heading || BLOCK.has(tag) || ["block", "flex", "grid", "list-item", "table", "table-row"].includes(getComputedStyle(el).display);
      if (block) flush();
      if (heading) buffer += "#".repeat(Number(tag[1])) + " ";
      if (tag === "LI") buffer += "- ";
      if (tag === "TD" || tag === "TH") buffer += " | ";
      const slots = tag === "SLOT" ? el.assignedNodes() : [];
      for (const child of slots.length ? slots : (el.shadowRoot || el).childNodes) walk(child);
      if (block) flush();
    }
    if (document.body) walk(document.body);
    flush();
    const page = document.scrollingElement || document.documentElement;
    return JSON.stringify({ title: document.title, address: location.href, lines, count,
      height: innerHeight, fullHeight: page.scrollHeight, scrollY: Math.round(scrollY) });
    """#

    struct Outline: Decodable, Equatable {
        var title: String, address: String
        var lines: [String]
        var count: Int, height: Int, fullHeight: Int, scrollY: Int

        /// As `read` prints it, cut at `outlineLimit` unless `all`.
        func text(all: Bool) -> String {
            var head = title.isEmpty ? address : "\(title) (\(address))"
            if fullHeight > height, height > 0 {
                let screens = (Double(fullHeight) / Double(height)).formatted(.number.precision(.fractionLength(0...1)))
                head += "\nThe page is \(screens) screens tall" + (scrollY > 0 ? ", scrolled down \(scrollY) points." : ".")
            }
            guard !lines.isEmpty else { return head + "\n\nThe page has nothing on it to read." }
            var body = "", cut = false
            for line in lines {
                if !all, body.count + line.count > outlineLimit { cut = true; break }
                body += line + "\n"
            }
            head += "\n\n" + body
            if cut { head += "\nThat's the first part of a long page. `sandshell-browser read --all` prints all of it." }
            if count > 0 { head += "\nNumbers in [brackets] name what can be clicked or typed in." }
            return head.trimmingCharacters(in: .newlines)
        }
    }

    /// Finds a target, scrolls it into view and says where it is: a `Found`.
    /// `how`: "ref", "css" or "name".
    static let find = library + #"""
    const answer = it => JSON.stringify(it);
    let el = null;
    if (how === "ref") el = S.refs.get(Number(target));
    else if (how === "css") {
      try { el = document.querySelector(target); } catch (e) { return answer({ error: JSON.stringify(target) + " isn't a CSS selector." }); }
    } else {
      const wanted = clean(target).toLowerCase();
      const all = everything(document).filter(e => !SKIP.has(e.tagName.toUpperCase()) && kind(e) && visible(e))
        .map(e => ({ el: e, name: name(e).toLowerCase() })).filter(c => c.name);
      let matches = all.filter(c => c.name === wanted);
      if (!matches.length) matches = all.filter(c => c.name.includes(wanted));
      matches = matches.filter(c => !matches.some(o => o !== c && c.el.contains(o.el)));
      if (matches.length > 1) return answer({ error: matches.length + " things are called that: " + matches.slice(0, 6).map(c => say(c.el)).join(", ")
        + ". Run `sandshell-browser read` and use the number of the one you mean." });
      el = matches.length ? matches[0].el : null;
    }
    if (!el || !el.isConnected) return answer({ missing: true });
    S.last = el;
    const label = say(el);
    if (!visible(el) && el.type !== "file") return answer({ error: label + " is hidden right now." });
    if (el.disabled || el.getAttribute("aria-disabled") === "true") return answer({ error: label + " is disabled right now." });
    if (scrolls) el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
    await new Promise(done => setTimeout(done, 60));
    const box = [...el.getClientRects()].find(r => r.width > 0 && r.height > 0) || el.getBoundingClientRect();
    const inView = (v, max) => scrolls ? Math.min(Math.max(v, 1), max - 1) : v;
    const x = inView(box.left + box.width / 2, innerWidth), y = inView(box.top + box.height / 2, innerHeight);
    let top = document.elementFromPoint(x, y);
    while (top && top.shadowRoot && top.shadowRoot.elementFromPoint(x, y) && top.shadowRoot.elementFromPoint(x, y) !== top) top = top.shadowRoot.elementFromPoint(x, y);
    const inside = (a, b) => { for (let e = b; e; e = up(e)) if (e === a) return true; return false; };
    const labels = el.labels ? [...el.labels] : [];
    const clear = !top || inside(el, top) || inside(top, el) || labels.some(l => inside(l, top));
    const drag = el.closest("[draggable], img, a[href]");
    return answer({ label, tag: el.tagName, type: el.tagName === "INPUT" ? el.type : "", secret: secret(el), editable: el.isContentEditable,
      covered: clear ? null : say(top), draggable: !!drag && drag.draggable, x, y, left: box.left, top: box.top, width: box.width, height: box.height });
    """#

    struct Found: Decodable, Equatable {
        var label: String?, tag: String?, type: String?, covered: String?, error: String?
        var missing: Bool?, secret: Bool?, editable: Bool?, draggable: Bool?
        var x: Double?, y: Double?, left: Double?, top: Double?, width: Double?, height: Double?
    }

    /// Where a point in child frame `child` is in this frame, brought into view.
    static let frameOffset = #"""
    const holder = window.__sandshell.kids.get(child);
    if (!holder || !holder.isConnected) return "null";
    const at = () => { const r = holder.getBoundingClientRect(), s = getComputedStyle(holder);
      return [r.left + holder.clientLeft + parseFloat(s.paddingLeft || 0), r.top + holder.clientTop + parseFloat(s.paddingTop || 0)]; };
    let [left, top] = at();
    if (left + x < 0 || left + x > innerWidth || top + y < 0 || top + y > innerHeight) {
      window.scrollBy({ left: left + x - innerWidth / 2, top: top + y - innerHeight / 2, behavior: "instant" });
      await new Promise(done => setTimeout(done, 60));
      [left, top] = at();
    }
    return JSON.stringify([left, top]);
    """#

    /// Puts `text` in the thing last found, once a click has put the cursor
    /// there. Returns a `Typed`.
    static let type = library + #"""
    const el = S.last, answer = it => JSON.stringify(it);
    if (!el || !el.isConnected) return answer({ error: "That went away before it could be typed in." });
    const tell = () => { el.dispatchEvent(new Event("input", { bubbles: true })); el.dispatchEvent(new Event("change", { bubbles: true })); };
    if (el.tagName === "SELECT") {
      const wanted = clean(text).toLowerCase(), options = Array.from(el.options);
      const option = options.find(o => clean(o.textContent).toLowerCase() === wanted) || options.find(o => o.value.toLowerCase() === wanted)
        || options.find(o => clean(o.textContent).toLowerCase().includes(wanted));
      if (!option) return answer({ error: say(el) + " has no choice called " + JSON.stringify(text) + ". It has: " + options.slice(0, 20).map(o => clean(o.textContent)).join(", ") + "." });
      el.value = option.value;
      tell();
      return answer({ did: "Chose " + JSON.stringify(clean(option.textContent)) + " in " + say(el) + "." });
    }
    const picker = el.tagName === "INPUT" && ["date", "time", "datetime-local", "month", "week", "color", "range"].includes(el.type);
    const field = el.tagName === "TEXTAREA" || (el.tagName === "INPUT" && !["checkbox", "radio", "button", "submit", "reset", "file", "image"].includes(el.type));
    if (!field && !el.isContentEditable) return answer({ error: say(el) + " isn't something to type in." });
    if (el.readOnly) return answer({ error: say(el) + " can't be changed." });
    const what = say(el), set = value => {
      const proto = el.tagName === "TEXTAREA" ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(proto, "value").set.call(el, value);
      tell();
    };
    if (picker) {
      set(text);
      return answer(el.value === "" ? { error: what + " didn't take " + JSON.stringify(text) + " (a " + el.type + " field)." } : { did: "Set " + what + " to " + JSON.stringify(el.value) + "." });
    }
    el.focus({ preventScroll: true });
    if (el.isContentEditable) {
      const range = document.createRange(), selection = window.getSelection();
      range.selectNodeContents(el);
      if (add) range.collapse(false);
      selection.removeAllRanges();
      selection.addRange(range);
    } else if (add) { try { el.setSelectionRange(el.value.length, el.value.length); } catch (e) {} } else el.select();
    const before = el.isContentEditable ? el.innerText : el.value;
    const done = text === "" ? document.execCommand("delete") : document.execCommand("insertText", false, text);
    if (!el.isContentEditable && (!done || (el.value === before && text !== "" && before !== text))) set(add ? before + text : text);
    return answer({ did: (text === "" ? "Cleared " : "Typed " + JSON.stringify(short(text, 60)) + " in ") + what + "." });
    """#

    struct Typed: Decodable, Equatable { var did: String?, error: String? }

    /// Whether the page's cursor is in a password, code or card field.
    static let focusIsSecret = library + #"""
    let el = document.activeElement;
    while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
    return JSON.stringify(!!el && secret(el));
    """#

    /// A drag of something the page made draggable. The real thing would start
    /// a drag on the user's own screen, following their pointer.
    static let dragAndDrop = #"""
    const from = document.elementFromPoint(x1, y1), to = document.elementFromPoint(x2, y2);
    const source = from && from.closest("[draggable], img, a[href]");
    if (!source || !to) return "false";
    const data = new DataTransfer();
    const send = (el, type, x, y) => el.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, composed: true, dataTransfer: data, clientX: x, clientY: y }));
    const tick = () => new Promise(done => setTimeout(done, 40));
    if (send(source, "dragstart", x1, y1)) {
      await tick(); send(to, "dragenter", x2, y2);
      await tick(); send(to, "dragover", x2, y2);
      await tick(); send(to, "drop", x2, y2);
    }
    send(source, "dragend", x2, y2);
    return "true";
    """#

    /// The width a page needs, where that's more than its view's and it says so:
    /// its own box is wider (a fixed width) and it won't scroll sideways, or,
    /// for `whole`, whatever is on it reaches further. Else 0. One that won't
    /// scroll may from now on: at its actual size the rest is out of reach.
    static let neededWidth = #"""
    const root = document.documentElement, body = document.body;
    if (!root || !body) return "0";
    const shut = e => /hidden|clip/.test(getComputedStyle(e).overflowX) || /hidden|clip/.test(getComputedStyle(e).overflowY);
    const own = Math.max(root.getBoundingClientRect().width, body.getBoundingClientRect().width), room = innerWidth + 1;
    // (`visible` on the root: the body's setting is the page's.)
    const rules = getComputedStyle(root).overflowX === "visible" ? body : root;
    const cut = own > room && /hidden|clip/.test(getComputedStyle(rules).overflowX);
    const short = location.protocol === "file:" && body.getBoundingClientRect().height > innerHeight + 1 && shut(rules);
    if (cut || short) root.style.setProperty("overflow", "auto", "important");
    const all = whole ? Math.max(own, root.scrollWidth) : 0;
    return JSON.stringify(whole ? (all > room ? Math.ceil(all) : 0) : (cut ? Math.ceil(own) : 0));
    """#

    /// Scrolls the page, or the part of it under the middle of the view.
    static let scroll = #"""
    const page = document.scrollingElement || document.documentElement;
    const can = e => e.scrollHeight > e.clientHeight + 4 && /auto|scroll|overlay/.test(getComputedStyle(e).overflowY);
    let box = page;
    if (page.scrollHeight <= innerHeight + 4)
      for (let e = document.elementFromPoint(innerWidth / 2, innerHeight / 2); e && e !== document.body; e = e.parentElement) if (can(e)) { box = e; break; }
    // The page itself scrolls by its window: a page with no doctype ignores it on its root.
    const whole = box === page, high = whole ? innerHeight : box.clientHeight, at = () => whole ? scrollY : box.scrollTop;
    const top = to === "top" ? -at() : to === "bottom" ? box.scrollHeight : dy + pages * high;
    (whole ? window : box).scrollBy({ left: dx, top, behavior: "instant" });
    await new Promise(done => setTimeout(done, 80));
    const below = Math.max(0, Math.round(box.scrollHeight - high - at()));
    return JSON.stringify(below > 1 ? "Scrolled. " + below + " points are below." : "Scrolled. This is the end.");
    """#

    static let hasText = #"""
    const want = text.replace(/\s+/g, " ").trim().toLowerCase();
    return JSON.stringify((document.body ? document.body.innerText : "").replace(/\s+/g, " ").toLowerCase().includes(want));
    """#

    /// What `eval` runs: `code` as an expression, or (`statements`) a function's body.
    static func eval(_ code: String, statements: Bool) -> String {
        let body = statements ? code : "return (\n\(code)\n);"
        return """
        const value = await (async () => { \(body)
        })();
        if (value === undefined) return "undefined";
        if (typeof value === "string") return value;
        if (value instanceof Node) return value.outerHTML || value.textContent || String(value);
        try { const text = JSON.stringify(value, null, 1); return text === undefined ? String(value) : text; } catch (e) { return String(value); }
        """
    }
}
