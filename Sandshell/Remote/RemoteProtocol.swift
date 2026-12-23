import AppKit
import Foundation

/// What Remote Control sends a remote device (the web client): chats as plain
/// Codable values. A device follows one session at a time — a full `State`
/// when it starts, then `Patch`es — plus the list of sessions it may open.
enum RemoteWire {
    /// Bumped when a change would break a client built for the old shape.
    static let version = 1
    /// A device opening a long chat gets its last items only; Show Earlier
    /// asks for this many more (`/api/events?session=<id>&items=<n>`).
    static let initialItemLimit = 300
    /// The most items a device may ask for at once.
    static let maxItemLimit = 20_000
    /// Text past this (a tool's output, a diff side) is cut short.
    static let textLimit = 20_000

    /// An agent's note for the person (`sandshell-notify`), to every device
    /// that can see its session.
    struct Alert: Codable, Equatable, Sendable {
        let session: UUID
        let title: String
        let message: String
    }

    struct SessionSummary: Codable, Equatable, Sendable {
        let id: UUID
        let name: String
        /// `AgentKind.rawValue`, and how it's written.
        let agent: String
        let agentName: String
        /// The session's folder, `~/…`.
        let folder: String
        let phase: Phase
        /// What it waits on you for (a permission's title, a question), if anything.
        let waiting: String?
        /// The DEBUG check session (a fake agent the device's /check drives).
        let isCheck: Bool
        /// What it asks, whole: the list's Needs You answers it there, without
        /// opening the chat.
        var permission: Permission? = nil
        var question: Question? = nil
        /// Its folder's colors, as the window's sidebar wears them.
        var color: FolderColors? = nil
    }

    /// A folder's color on a device: the list's ground and text, a row's tile,
    /// Send. The Mac works them out (`DeskColors`), for a light and a dark page.
    struct FolderColors: Codable, Equatable, Sendable {
        /// Every color `#rrggbb`.
        struct Shades: Codable, Equatable, Sendable {
            let ground: String
            let ink: String
            let dim: String
            let tile: String
            let sendFill: String
            let sendInk: String
        }
        let light: Shades
        let dark: Shades
    }

    /// What a device's message came to (the answer to its `send`): the item
    /// it made, which the page's own copy gives way to when it arrives; or
    /// queued behind the turn (or the start).
    struct Sent: Codable, Equatable, Sendable {
        var ok = true
        /// The message's id in the items (nil: not shown yet, or queued).
        var item: String?
        var queued: Bool?
    }

    enum Phase: String, Codable, Sendable {
        case starting, ready, running, closed

        init(_ phase: ChatSession.Phase) {
            self = switch phase {
            case .starting: .starting
            case .ready: .ready
            case .running: .running
            case .closed: .closed
            }
        }
    }

    struct Item: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case user, text, thought, tool, plan, notice, image, changes }
        /// Unique among a session's items (`items(_:session:)`): a device keys its views by it.
        var id: String
        let kind: Kind
        var text: String?
        var attachments: [String]?
        /// A message's attachments that are images: each one's address, in
        /// the attachments' places ("" for one that isn't an image).
        var thumbs: [String]?
        var isError: Bool?
        var tool: Tool?
        var plan: [PlanEntry]?
        /// An image's address on this server (`/api/sessions/<id>/images/<item>/0`).
        var image: String?
        var paths: [String]?
        var restored: Bool?
        /// The turn a file change report is for (its Undo).
        var turn: String?
    }

    struct Tool: Codable, Equatable, Sendable {
        let title: String
        let kind: String
        let status: String
        let input: String
        let output: String
        let diffs: [Diff]
        /// Addresses of its images.
        let images: [String]
    }

    struct Diff: Codable, Equatable, Sendable {
        let path: String
        let oldText: String?
        let newText: String
    }

    struct PlanEntry: Codable, Equatable, Sendable {
        let content: String
        let status: String
    }

    struct Choice: Codable, Equatable, Sendable {
        let id: String
        let name: String
    }

    struct Permission: Codable, Equatable, Sendable {
        struct Option: Codable, Equatable, Sendable { let id: String; let name: String; let kind: String }
        /// Which prompt an answer is for (its JSON-RPC id), so a stale answer is ignored.
        let id: String
        let title: String
        let options: [Option]
    }

    struct Question: Codable, Equatable, Sendable {
        struct Field: Codable, Equatable, Sendable {
            /// choice | multiChoice | text | number | toggle
            let kind: String
            let id: String
            let title: String?
            let detail: String?
            let required: Bool
            let options: [Option]?
            let secret: Bool?
            /// For a choice's "Other…": the text field it goes with.
            let companionOf: String?
            /// A number that must be whole.
            var integer: Bool? = nil
            /// What it's filled in with.
            var defaultValue: JSONValue? = nil
        }
        struct Option: Codable, Equatable, Sendable {
            let id: String
            let name: String
            let detail: String?
            /// A mockup or snippet, shown while it's picked or pointed at.
            let preview: String?
        }
        let id: String
        let message: String
        /// A sign-in link to open instead of a form.
        let url: String?
        let fields: [Field]
    }

    struct Usage: Codable, Equatable, Sendable {
        let used: Int
        let size: Int
        let cost: Double?
    }

    /// Everything about one session but its items.
    struct Status: Codable, Equatable, Sendable {
        let phase: Phase
        let closedReason: String?
        let permission: Permission?
        let question: Question?
        let modes: [Choice]
        let currentMode: String?
        let usage: Usage?
        /// Messages waiting for the turn to end, in the order they'll go.
        var queue: [Queued] = []
        /// The agent's own models (not Claude's: its chooser is the Mac's
        /// catalog, `docs/one-chat-page.md` slice 2), and the one in use.
        var models: [Choice] = []
        var currentModel: String? = nil
        /// A Claude chat's model and effort (`ClaudeChooser`); nil: another
        /// agent, or no window to apply a pick.
        var claude: ClaudeChooser? = nil
        /// Who it's signed in as: the chooser's Account section (`AgentAccount.chooserLines`).
        var account: [String] = []
        /// Whose Claude and where it runs ("you@x · Sandbox"), beside the chooser.
        var place: String? = nil
        /// What you're working on here, on the chat bar (`WorkingOn`); nil: nothing to show.
        var workingOn: WorkingOnNote? = nil
        /// The agent's guess at your next message (the placeholder; Tab takes it).
        var suggestion: String? = nil
        /// What's typed and not sent, and by which page.
        var draft: ChatDraftText? = nil
        /// Where a `!` and a `&` line run, said while one's typed.
        var runs: Runs? = nil
        /// Another app mid-turn in the conversation ("the Claude app"): a
        /// message now would fork it.
        var otherApp: String? = nil
        /// The cards above the composer that aren't the agent's turn asking
        /// (`permission`, `question`), nil while there's nothing to say.
        var browser: BrowserAsk? = nil
        var network: NetworkAsk? = nil
        var signIn: SignIn? = nil
        var start: Start? = nil
        /// The running turn's plan, pinned.
        var plan: Plan? = nil
        /// It stopped on its own, and can be started again (`reconnect`).
        var canReconnect: Bool? = nil
    }

    /// The bar on the chat bar: the job, and what came before.
    /// Times are milliseconds since 1970, for the page to say in its own way.
    struct WorkingOnNote: Codable, Equatable, Sendable {
        /// Put away in this chat: just its history, and the way back.
        var isHidden = false
        /// You wrote the last job's words: they stay until it's unlocked.
        var isLocked = false
        /// Oldest first; the last is what it's on.
        var jobs: [Job] = []

        struct Job: Codable, Equatable, Sendable {
            let text: String
            let since: Double
            /// It began some time before `since`.
            let isOlder: Bool
            /// How long the agent worked on it ("1h 05m"); nil: not a second yet.
            let worked: String?
        }
    }

    struct Queued: Codable, Equatable, Sendable {
        let id: String
        let text: String
        /// What's attached, by name.
        let files: [String]
    }

    /// The agent wants a browser in a folder that hasn't allowed agents one.
    struct BrowserAsk: Codable, Equatable, Sendable {
        let title: String
        let detail: String
    }

    /// A host the chat's sandbox is waiting to reach (the first; `detail` names the others).
    struct NetworkAsk: Codable, Equatable, Sendable {
        let id: String
        let title: String
        let detail: String
        /// What it can be answered (`NetworkAnswer`), in the Mac's words.
        let answers: [Answer]

        struct Answer: Codable, Equatable, Sendable {
            let id: NetworkAnswer
            let title: String
            /// For every sandbox: the Mac's to give.
            let isEverywhere: Bool
        }
    }

    /// Claude refused the sign-in (`ClaudeSignIn.Help`).
    struct SignIn: Codable, Equatable, Sendable {
        let title: String
        let detail: String
        /// Signing in from here fixes it (Sign In…, on the Mac).
        let offersSignIn: Bool
    }

    /// How a slow or failed start is going.
    struct Start: Codable, Equatable, Sendable {
        struct Step: Codable, Equatable, Sendable {
            /// "+1.2s"
            let at: String
            let text: String
            let detail: String?
            let isError: Bool
        }
        let title: String
        let failed: Bool
        let steps: [Step]
        /// All of it as text, for Copy Details.
        let details: String
    }

    /// The plan's one line, and its entries.
    struct Plan: Codable, Equatable, Sendable {
        let headline: String
        /// The headline's mark: pending | in_progress | completed
        let status: String
        /// "3 of 6"
        let count: String
        let isComplete: Bool
        let entries: [PlanEntry]
    }

    /// A queued message taken back out to edit.
    struct Unqueued: Codable, Equatable, Sendable {
        struct Image: Codable, Equatable, Sendable { let name: String; let mimeType: String; let data: String }
        var text: String? = nil
        /// Files its text mentions (`@path`), in the chat's folder.
        var files: [String]? = nil
        /// Its pictures, for a device (the window holds them itself).
        var images: [Image]? = nil
    }

    struct Runs: Codable, Equatable, Sendable {
        let sandbox: String
        let mac: String
    }

    /// One thing a `/…` or `@…` being typed could be.
    struct Completion: Codable, Equatable, Sendable {
        /// command | file
        let kind: String
        /// The command's name, or the file's path in the chat's folder.
        let value: String
        let title: String
        let detail: String
    }

    /// Claude's model and effort, as the window's chooser has them
    /// (`ClaudeChoosers`): what the title says, and every choice. A Default
    /// choice's id is "" ("Default (Opus 5.5)": never just "Default").
    struct ClaudeChooser: Codable, Equatable, Sendable {
        /// The title's halves: "Opus 5.5", "High".
        let model: String
        let effort: String
        /// Default, then the catalog's current models; the rest under Older.
        let models: [Choice]
        let older: [Choice]
        /// The one checked ("" Default; an id neither list has: none, an Other model id).
        let currentModel: String
        let efforts: [Choice]
        let currentEffort: String
    }

    /// A session as a device first sees it.
    struct State: Codable, Equatable, Sendable {
        let session: SessionSummary
        let status: Status
        let items: [Item]
        /// Older items left out (`initialItemLimit`).
        let omitted: Int
        /// The revision this is (`Feed`): the next patch's `base`.
        var rev: Int?

        /// The chat's last `limit` items (the rest `omitted`).
        init(session: SessionSummary, status: Status, items all: [Item], limit: Int, rev: Int? = nil) {
            let shown = all.suffix(max(1, limit))
            self.init(session: session, status: status, items: Array(shown), omitted: all.count - shown.count, rev: rev)
        }

        init(session: SessionSummary, status: Status, items: [Item], omitted: Int, rev: Int? = nil) {
            self.session = session
            self.status = status
            self.items = items
            self.omitted = omitted
            self.rev = rev
        }
    }

    /// How many items a device asked to see (`items=` on its event stream):
    /// the usual tail if it didn't say, never more than `maxItemLimit`.
    static func itemLimit(_ asked: String?) -> Int {
        guard let asked, let n = Int(asked), n > 0 else { return initialItemLimit }
        return min(n, maxItemLimit)
    }

    /// What changed since the last patch (or the state).
    struct Patch: Codable, Equatable, Sendable {
        let session: UUID
        /// Items new or changed since.
        let upserts: [Item]
        /// Every item id in order — sent only when the order isn't the old one
        /// plus the new ids appended (an item went, or one was inserted).
        let order: [String]?
        let status: Status?
        /// The revision it applies to, and the one it makes (`Feed`): a
        /// device that isn't at `base` missed something and asks for the state.
        var base: Int?
        var rev: Int?
        /// Items whose text only grew (a streaming reply, a thought): what
        /// was added, not the whole text again (it was, every 80 ms).
        var appends: [Append]?
    }

    struct Append: Codable, Equatable, Sendable {
        let id: String
        let text: String
    }

    /// The patch that takes a device from `old` to `new` (nil: nothing changed).
    static func patch(session: UUID, from old: [Item], to new: [Item],
                      oldStatus: Status?, newStatus: Status) -> Patch? {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let upserts = new.filter { before[$0.id] != $0 }
        let oldIDs = old.map(\.id), newIDs = new.map(\.id)
        // Appending keeps the order: the device adds new ids at the end.
        let appended = newIDs.count >= oldIDs.count && Array(newIDs.prefix(oldIDs.count)) == oldIDs
        let status = oldStatus == newStatus ? nil : newStatus
        if upserts.isEmpty, appended, status == nil { return nil }
        return Patch(session: session, upserts: upserts, order: appended ? nil : newIDs, status: status)
    }

    // MARK: From the chat's own types

    /// The chat's items for a device, each id unique (`Feed`).
    static func items(_ items: [ChatItem], session: UUID) -> [Item] {
        var feed = Feed(session: session)
        feed.rebuild(items)
        return feed.items
    }

    /// What one chat's devices were last sent, and what to send them next.
    ///
    /// Scales with what changed, not with the chat: an item the chat didn't
    /// touch is the same value (its strings share storage), so comparing it is
    /// cheap, and only changed items are converted. Every id it sends is
    /// unique — the chat's own can repeat, and a device keys its views by id
    /// (a repeat becomes `<id>~2`, `<id>~3`…). Each state and patch is
    /// numbered: a device that missed one asks for the state again.
    struct Feed {
        let session: UUID
        private(set) var rev = 0
        private(set) var items: [Item] = []
        private(set) var status: Status?
        private var chat: [ChatItem] = []
        private var idCounts: [String: Int] = [:]

        init(session: UUID) { self.session = session }

        /// Everything, for a device starting (or starting over): a new
        /// revision, unless nothing changed since the last one.
        mutating func state(_ new: [ChatItem], status newStatus: Status) -> (items: [Item], status: Status, rev: Int) {
            let unchanged = rev > 0 && status == newStatus && chat.count == new.count
                && zip(chat, new).allSatisfy { Self.same($0, $1) }
            if !unchanged {
                rebuild(new)
                status = newStatus
                rev += 1
            }
            return (items, newStatus, rev)
        }

        /// What changed since the last state or patch (nil: nothing did).
        mutating func patch(_ new: [ChatItem], status newStatus: Status) -> Patch? {
            let old = chat
            // Usually the same items in the same places, some changed and some
            // added at the end (streaming, a tool's update): only those go.
            var changed: [Int] = []
            var inPlace = new.count >= old.count
            if inPlace {
                for i in old.indices where !Self.same(old[i], new[i]) {
                    guard old[i].id == new[i].id else { inPlace = false; break }
                    changed.append(i)
                }
            }
            var order: [String]?
            var appends: [Append] = []
            if inPlace {
                var upserted: [Int] = []
                for i in changed {
                    let fresh = convert(new[i], id: items[i].id)
                    if let added = Self.added(from: items[i], to: fresh) {
                        appends.append(Append(id: fresh.id, text: added))
                    } else {
                        upserted.append(i)
                    }
                    items[i] = fresh
                }
                changed = upserted + Array(old.count..<new.count)
                for item in new[old.count...] { items.append(convertUnique(item)) }
                chat = new
            } else {
                // Items went or moved (a reload, a retry): send the order whole.
                let before = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                rebuild(new)
                changed = items.indices.filter { before[items[$0].id] != items[$0] }
                order = items.map(\.id)
            }
            let statusChanged = status != newStatus
            status = newStatus
            guard !changed.isEmpty || !appends.isEmpty || order != nil || statusChanged else { return nil }
            let base = rev
            rev += 1
            return Patch(session: session, upserts: changed.map { items[$0] }, order: order,
                         status: statusChanged ? newStatus : nil, base: base, rev: rev,
                         appends: appends.isEmpty ? nil : appends)
        }

        /// What was added to an item whose text only grew (and nothing else
        /// about it changed); nil if it changed some other way.
        static func added(from old: Item, to new: Item) -> String? {
            guard [.text, .thought].contains(new.kind), let was = old.text, let now = new.text,
                  now.utf8.count > was.utf8.count, now.utf8.starts(with: was.utf8) else { return nil }
            var probe = new
            probe.text = was
            guard probe == old else { return nil }
            return String(decoding: now.utf8.dropFirst(was.utf8.count), as: UTF8.self)
        }

        /// The status alone (the items held back meanwhile).
        mutating func patch(status newStatus: Status) -> Patch? {
            guard status != newStatus else { return nil }
            status = newStatus
            let base = rev
            rev += 1
            return Patch(session: session, upserts: [], order: nil, status: newStatus, base: base, rev: rev)
        }

        fileprivate mutating func rebuild(_ new: [ChatItem]) {
            idCounts = [:]
            chat = new
            items = new.map { convertUnique($0) }
        }

        private func convert(_ item: ChatItem, id: String) -> Item {
            var converted = RemoteWire.item(from: item, session: session)
            converted.id = id
            return converted
        }

        private mutating func convertUnique(_ item: ChatItem) -> Item {
            var converted = RemoteWire.item(from: item, session: session)
            let n = idCounts[converted.id, default: 0] + 1
            idCounts[converted.id] = n
            if n > 1 { converted.id += "~\(n)" }
            return converted
        }

        /// An image never changes once it's there: its id says enough (no
        /// comparing its bytes on every flush).
        private static func same(_ a: ChatItem, _ b: ChatItem) -> Bool {
            if case .image(let x, _) = a, case .image(let y, _) = b { return x == y }
            return a == b
        }
    }

    static func item(from item: ChatItem, session: UUID) -> Item {
        switch item {
        case .user(_, let text, let attachments):
            let thumbs = attachments.indices.map {
                ImageThumbnail.isImage(attachments[$0]) ? imagePath(session: session, item: item.id, index: $0) : ""
            }
            return Item(id: item.id, kind: .user, text: text, attachments: attachments.isEmpty ? nil : attachments,
                        thumbs: thumbs.contains { !$0.isEmpty } ? thumbs : nil)
        case .agentText(_, let text):
            return Item(id: item.id, kind: .text, text: text)
        case .thought(_, let text):
            return Item(id: item.id, kind: .thought, text: text)
        case .tool(let call):
            return Item(id: item.id, kind: .tool, tool: tool(call, itemID: item.id, session: session))
        case .plan(_, let entries):
            return Item(id: item.id, kind: .plan, plan: entries.map { PlanEntry(content: $0.content, status: $0.status) })
        case .notice(_, let text, let isError):
            return Item(id: item.id, kind: .notice, text: text, isError: isError ? true : nil)
        case .image:
            return Item(id: item.id, kind: .image, image: imagePath(session: session, item: item.id, index: 0))
        case .fileChanges(let turn, let paths, let restored):
            return Item(id: item.id, kind: .changes, paths: paths, restored: restored ? true : nil, turn: turn)
        }
    }

    private static func tool(_ call: ChatItem.ToolCall, itemID: String, session: UUID) -> Tool {
        Tool(title: call.title, kind: call.kind, status: call.status, input: clip(call.input), output: clip(call.output),
             diffs: call.diffs.map { Diff(path: $0.path, oldText: $0.oldText.map(clip), newText: clip($0.newText)) },
             images: call.images.indices.map { imagePath(session: session, item: itemID, index: $0) })
    }

    static func imagePath(session: UUID, item: String, index: Int) -> String {
        "/api/sessions/\(session.uuidString)/images/\(item)/\(index)"
    }

    /// The image an address names, from the chat's items.
    static func image(in items: [ChatItem], item: String, index: Int) -> Data? {
        guard let found = items.first(where: { $0.id == item }) else { return nil }
        switch found {
        case .image(_, let data): return index == 0 ? data : nil
        case .tool(let call): return call.images.indices.contains(index) ? call.images[index] : nil
        default: return nil
        }
    }

    static func clip(_ text: String) -> String {
        // Bytes first: counting characters walks the whole text (a tool's output can be megabytes).
        text.utf8.count <= textLimit || text.count <= textLimit ? text : String(text.prefix(textLimit)) + "\n… (cut short)"
    }

    static func permission(_ p: PendingPermission?) -> Permission? {
        p.map { Permission(id: $0.id.compactString, title: $0.title,
                           options: $0.options.map { .init(id: $0.id, name: $0.name, kind: $0.kind) }) }
    }

    static func question(_ q: AgentQuestion?) -> Question? {
        guard let q else { return nil }
        let url: String? = if case .url(let u, _) = q.mode { u.absoluteString } else { nil }
        let fields = q.fields.map { f -> Question.Field in
            let (kind, options, secret): (String, [AgentQuestion.Option]?, Bool?) = switch f.kind {
            case .choice(let o): ("choice", o, nil)
            case .multiChoice(let o): ("multiChoice", o, nil)
            case .text(let s): ("text", nil, s ? true : nil)
            case .number: ("number", nil, nil)
            case .toggle: ("toggle", nil, nil)
            }
            return .init(kind: kind, id: f.id, title: f.title, detail: f.detail, required: f.required,
                         options: options?.map { .init(id: $0.value, name: $0.title, detail: $0.detail, preview: $0.preview) },
                         secret: secret, companionOf: f.companionOf,
                         integer: f.kind == .number(integer: true) ? true : nil, defaultValue: f.defaultValue)
        }
        return Question(id: q.id, message: q.message, url: url, fields: fields)
    }

    /// The JSON a device's answer to `question` stands for.
    static func answer(_ action: String, content: [String: JSONValue]?) -> AgentQuestion.Answer? {
        switch action {
        case "accept": .accept(content ?? [:])
        case "decline": .decline
        case "cancel": .cancel
        default: nil
        }
    }
}

extension RemoteWire.Status {
    @MainActor init(_ chat: ChatSession) {
        let reason: String? = if case .closed(let why) = chat.phase { why } else { nil }
        self.init(phase: .init(chat.phase), closedReason: reason,
                  permission: RemoteWire.permission(chat.permission),
                  question: RemoteWire.question(chat.question),
                  modes: chat.modes.map { .init(id: $0.id, name: $0.name) },
                  currentMode: chat.currentMode,
                  // Claude's cost is the conversation's, priced from its transcript (as the window's ring).
                  usage: chat.usage.map { .init(used: $0.used, size: $0.size,
                                                cost: chat.agent == .claude ? ClaudeReadout.cost(of: chat.claudeStatus) : $0.cost) },
                  queue: chat.queue.items.map { .init(id: $0.id.uuidString, text: $0.text, files: $0.attachments.map(\.displayName)) },
                  models: chat.agent == .claude ? [] : chat.models.map { .init(id: $0.id, name: $0.name) },
                  currentModel: chat.agent == .claude ? nil : chat.currentModel,
                  claude: chat.agent == .claude && chat.applyClaudeModel != nil ? RemoteWire.ClaudeChooser(chat) : nil,
                  account: chat.account?.chooserLines ?? [],
                  place: chat.placeText?(),
                  workingOn: chat.workingOn.shown.map(RemoteWire.WorkingOnNote.init),
                  suggestion: chat.suggestedPrompt,
                  draft: chat.draft,
                  runs: RemoteWire.Runs(sandbox: chat.whereItRuns(.sandbox("")), mac: chat.whereItRuns(.mac(""))),
                  otherApp: chat.otherAppIsWorking ? chat.otherWriterName : nil,
                  browser: chat.browserAsk.map { folder in
                      let ask = chat.browserQuestion(folder: folder)
                      return .init(title: ask.title, detail: ask.detail)
                  },
                  network: chat.networkRequests.first.flatMap { first in
                      chat.networkQuestion(chat.networkRequests).map {
                          .init(id: first.id, title: $0.title, detail: $0.detail,
                                answers: first.answers.map {
                                    .init(id: $0, title: $0 == .allowForNow ? $0.verb : $0.title(), isEverywhere: $0.isEverywhere)
                                })
                      }
                  },
                  signIn: chat.signInHelp.map { .init(title: $0.title, detail: $0.detail, offersSignIn: $0.offersSignIn) },
                  start: chat.showsStartDetails ? RemoteWire.Start(chat) : nil,
                  plan: chat.turnPlan.flatMap(RemoteWire.Plan.init),
                  canReconnect: chat.needsReconnect && chat.onReconnect != nil ? true : nil)
    }
}

extension RemoteWire.WorkingOnNote {
    init(_ note: WorkingOn.Note) {
        self.init(isHidden: note.isHidden, isLocked: note.isLocked, jobs: note.jobs.map {
                      .init(text: $0.text, since: ($0.since.timeIntervalSince1970 * 1000).rounded(), isOlder: $0.isOlder,
                            worked: $0.worked >= 1 ? Format.workTime($0.worked) : nil)
                  })
    }
}

extension RemoteWire.Start {
    @MainActor init(_ chat: ChatSession) {
        let failed = if case .closed = chat.phase { true } else { false }
        self.init(title: chat.startTitle, failed: failed,
                  steps: chat.startSteps.map { step in
                      .init(at: String(format: "+%.1fs", step.at.timeIntervalSince(chat.startBegan ?? step.at)),
                            text: step.text, detail: step.detail, isError: step.isError)
                  },
                  details: chat.startDetails)
    }
}

extension RemoteWire.Plan {
    /// Nil for an empty plan.
    init?(_ entries: [ChatItem.PlanEntry]) {
        guard let progress = PlanProgress(entries) else { return nil }
        let status = switch progress.headlineState {
        case .pending: "pending"
        case .inProgress: "in_progress"
        case .completed: "completed"
        }
        self.init(headline: progress.headline, status: status, count: progress.count, isComplete: progress.isComplete,
                  entries: entries.map { .init(content: $0.content, status: $0.status) })
    }
}

extension RemoteWire.ClaudeChooser {
    /// The chat's, built as the window's chooser is (`ChatSessionView.showUsage`).
    @MainActor init(_ chat: ChatSession) {
        let defaults = ClaudeDefaults.resolve(chat)
        let shown = chat.displayedModel
        let menu = ClaudeModelCatalog.shared.menu
        func choices(_ list: [ClaudeModelChoice]) -> [RemoteWire.Choice] {
            list.compactMap { c in c.id.map { .init(id: $0, name: c.title) } }
        }
        let models = [RemoteWire.Choice(id: "", name: ClaudeChoosers.defaultTitle(defaults.model))] + choices(menu.current)
        let older = choices(menu.older)
        // Live ids can carry Claude Code's "[1m]"; the catalog's don't.
        let current = shown.map { id in
            (models + older).first { !$0.id.isEmpty && ClaudePriceBook.normalize($0.id) == ClaudePriceBook.normalize(id) }?.id ?? id
        } ?? ""
        self.init(model: shown.map(ClaudeReadout.modelTitle) ?? defaults.model ?? "Model",
                  effort: chat.launchEffort.map(ClaudeReadout.effortTitle) ?? defaults.effort ?? "Effort",
                  models: models, older: older, currentModel: current,
                  efforts: ClaudeEffortChoice.catalog.map {
                      .init(id: $0.id ?? "", name: $0.id == nil ? ClaudeChoosers.defaultTitle(defaults.effort) : $0.title)
                  },
                  currentEffort: chat.launchEffort ?? "")
    }
}

extension RemoteWire.FolderColors {
    /// The folder's, from its look (`RootProfile`): the sidebar's own colors,
    /// its icon's as the tile, and Send as the window's composer fills it.
    init(_ profile: RootProfile) {
        func css(_ color: NSColor) -> String { "#" + color.hexString }
        func shades(dark: Bool) -> Shades {
            let desk = DeskColors(sidebarHex: profile.sidebarHex, dark: dark)
            let send = ComposerSendButton.accent(sidebarHex: profile.sidebarHex, dark: dark)
            return Shades(ground: css(desk.side), ink: css(desk.ink), dim: css(desk.dim),
                          tile: css(.hex(profile.colorHex)), sendFill: css(send.fill), sendInk: css(send.ink))
        }
        self.init(light: shades(dark: false), dark: shades(dark: true))
    }
}
