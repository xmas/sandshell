import Foundation

/// Remote Control's HTTP API and the web client's files:
///
///     GET  /                              the web client (remote/web); /s/<id>, /check and /pair too
///     POST /api/pair                      {code | secret, name} → the device's cookie
///     GET  /api/info                      this Mac, and the sessions it shares (401: pair first)
///     GET  /api/events[?session=<id>[&items=<n>]]
///                                         event stream: hello, sessions, state, patch, gone (states
///                                         carry the chat's last n items, 300 if it doesn't say)
///     GET  /api/sessions/<id>/images/<item>/<n>
///     POST /api/sessions/<id>/send        {text, images: [{name, mimeType, data(base64)}], client}
///                                         → {ok, item | queued}: the message's item, or queued;
///                                         the same `client` again gets the same answer, sent once
///                                         files: [path in the chat's folder] go with it (@ mentions);
///                                         409 {busy: <app>} while another app is mid-turn in the
///                                         conversation, unless `anyway`
///     POST /api/sessions/<id>/draft       {text, by}: what's typed and not sent, one for every page
///     POST /api/sessions/<id>/complete    {token: "/…" | "@…"} → {items: [{kind, value, title, detail}]}
///     POST /api/sessions/<id>/cancel
///     POST /api/sessions/<id>/permission  {permission, option (null: cancel)}
///     POST /api/sessions/<id>/question    {question, action: accept|decline|cancel, content}
///     POST /api/sessions/<id>/browser     {allow}: a device may only say no
///     POST /api/sessions/<id>/network     {request, answer: allow | dismiss} for the chat's own sandbox
///     POST /api/sessions/<id>/sendAgain   after a refused sign-in → {text} when it had files (finish it by hand)
///     POST /api/sessions/<id>/reconnect   a chat whose agent stopped
///     POST /api/sessions/<id>/unqueue     {id, edit} → {text, files, images} to edit, {} when just removed
///     POST /api/sessions/<id>/mode        {mode}
///     POST /api/check                     a device's /check results; GET /api/checks lists them
///
/// Who may use the API: this Mac (a browser here, or an SSH tunnel's far end —
/// both arrive on loopback, for 127.0.0.1), or a paired device (its cookie).
/// Requests must name this server in `Host` (a DNS-rebinding page can't), and
/// POSTs must carry `X-Sandshell: 1` (another site's page can't send that
/// without a CORS preflight, which is never allowed).
@MainActor
final class RemoteRoutes {
    private unowned let hub: RemoteHub
    private let devices: RemoteDevices
    private let pairing: RemotePairing
    /// The port the server took (for the Host check).
    var port: UInt16 = RemoteHub.defaultPort
    /// Listening on the home network: its names for this Mac are this server's too.
    var homeNetwork = false
    /// This Mac's tailnet names and IPs, while Tailscale is on.
    var tailnetNames: [String] = []

    static let cookieName = "sandshell_device"

    /// Who made a request.
    enum Caller: Equatable {
        case thisMac
        case device(UUID)

        var deviceID: UUID? { if case .device(let id) = self { id } else { nil } }
    }

    init(hub: RemoteHub, devices: RemoteDevices = .shared, pairing: RemotePairing = .shared) {
        self.hub = hub
        self.devices = devices
        self.pairing = pairing
    }

    func handle(_ request: HTTPServer.Request) -> HTTPServer.Reply {
        guard hostAllowed(request.headers["host"]) else {
            Log.info(.app, "remote: refused \(request.method) \(request.path) for Host \(request.headers["host"] ?? "-")")
            return .response(.error(403, "Unknown host"))
        }
        let parts = request.segments
        guard parts.first == "api" else { return .response(file(request)) }
        let rest = Array(parts.dropFirst())
        if request.method == "POST", rest == ["pair"] { return .response(pair(request)) }
        guard let caller = caller(request) else {
            return .response(.json(["error": "Pair this device with the Mac first", "pairing": "required",
                                    "host": RemoteHub.hostName], status: 401))
        }
        switch (request.method, rest) {
        case ("GET", ["info"]):
            return .response(.json(hub.hello(for: caller)))
        case ("GET", ["events"]):
            let session = request.query["session"].flatMap(UUID.init(uuidString:))
            let items = RemoteWire.itemLimit(request.query["items"])
            return .events { [hub] stream in hub.attach(stream, following: session, items: items, caller: caller) }
        case ("GET", let p) where p.count == 5 && p[0] == "sessions" && p[2] == "images":
            guard let id = UUID(uuidString: p[1]), let index = Int(p[4]),
                  let data = hub.image(id, item: p[3], index: index) else { return .response(.error(404, "No such image")) }
            return .response(HTTPServer.Response(status: 200, headers: ["Content-Type": Self.imageType(data),
                                                                         "Cache-Control": "private, max-age=86400"],
                                                 body: data))
        case ("GET", ["checks"]):
            return .response(.json(hub.checkReports))
        case ("POST", ["check"]):
            guard request.headers["x-sandshell"] == "1" else { return .response(.error(403, "Missing X-Sandshell header")) }
            guard let report = try? JSONDecoder().decode(RemoteHub.CheckReport.self, from: request.body) else {
                return .response(.error(400, "Expected {device, userAgent, results}"))
            }
            hub.record(report, from: Self.clientAddress(request))
            return .response(.json(["ok": true]))
        case ("POST", let p) where p.count == 3 && p[0] == "sessions":
            guard request.headers["x-sandshell"] == "1" else { return .response(.error(403, "Missing X-Sandshell header")) }
            guard let id = UUID(uuidString: p[1]) else { return .response(.error(404, "No such session")) }
            if p[2] == "complete" {
                guard let token = (try? JSONDecoder().decode(CompleteBody.self, from: request.body))?.token else {
                    return .response(.error(400, "Expected {token}"))
                }
                guard let chat = try? hub.chatToDrive(id) else { return .response(.error(404, "No such session")) }
                return .later { await Self.complete(token, in: chat) }
            }
            return .response(command(p[2], session: id, body: request.body))
        case (_, let p) where !p.isEmpty:
            return .response(.error(request.method == "GET" ? 404 : 405, "No such endpoint"))
        default:
            return .response(.error(404, "No such endpoint"))
        }
    }

    // MARK: Who's asking

    /// This Mac, a paired device, or nobody we know.
    func caller(_ request: HTTPServer.Request) -> Caller? {
        if Self.isThisMac(request) { return .thisMac }
        guard let token = Self.cookie(Self.cookieName, in: request.headers["cookie"]),
              let device = devices.device(forToken: token) else { return nil }
        devices.touch(device.id, from: Self.clientAddress(request), at: Self.host(request))
        return .device(device.id)
    }

    /// A browser on this Mac (or an SSH tunnel's far end): it came in on
    /// loopback, for a loopback name, and no proxy forwarded it (a proxy here,
    /// like `tailscale serve`, carries someone else's request).
    static func isThisMac(_ request: HTTPServer.Request) -> Bool {
        guard request.peerIsLoopback, let host = request.headers["host"] else { return false }
        let forwarded = ["x-forwarded-for", "forwarded", "x-forwarded-host", "tailscale-user-login"]
        return forwarded.allSatisfy { request.headers[$0] == nil }
            && RemoteAddresses.loopbackNames.contains(RemoteAddresses.hostName(host).name)
    }

    /// The device's address (a proxy's `X-Forwarded-For`, else the peer).
    static func clientAddress(_ request: HTTPServer.Request) -> String {
        request.headers["x-forwarded-for"]?.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) }
            ?? request.peer
    }

    /// The name a request was for, without its port.
    private static func host(_ request: HTTPServer.Request) -> String? {
        request.headers["host"].map { RemoteAddresses.hostName($0).name }
    }

    static func cookie(_ name: String, in header: String?) -> String? {
        for part in (header ?? "").split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, pair[0] == name, !pair[1].isEmpty { return pair[1] }
        }
        return nil
    }

    private func hostAllowed(_ header: String?) -> Bool {
        guard let header else { return false }
        let (name, port) = RemoteAddresses.hostName(header)
        guard port == nil || port == self.port else { return false }
        if RemoteAddresses.loopbackNames.contains(name) || tailnetNames.contains(name) { return true }
        return homeNetwork && homeHosts.contains(name)
    }

    /// The home network's names for this Mac (re-read every few seconds: the
    /// Mac may change networks).
    private var homeHosts: Set<String> {
        if Date.now.timeIntervalSince(homeHostsRead) > 5 {
            cachedHomeHosts = Set(RemoteAddresses.homeNetworkHosts().map { $0.lowercased() })
            homeHostsRead = .now
        }
        return cachedHomeHosts
    }
    private var cachedHomeHosts: Set<String> = []
    private var homeHostsRead = Date.distantPast

    // MARK: Pairing

    private struct PairBody: Decodable { let code: String?; let secret: String?; let name: String? }

    private func pair(_ request: HTTPServer.Request) -> HTTPServer.Response {
        guard request.headers["x-sandshell"] == "1" else { return .error(403, "Missing X-Sandshell header") }
        guard let body = try? JSONDecoder().decode(PairBody.self, from: request.body) else {
            return .error(400, "Expected {code or secret, name}")
        }
        switch pairing.redeem(code: body.code, secret: body.secret, name: body.name ?? "Device") {
        case .paired(let device, let token):
            devices.touch(device.id, from: Self.clientAddress(request), at: Self.host(request))
            var response = HTTPServer.Response.json(["ok": true, "device": .string(device.name)] as JSONValue)
            response.headers["Set-Cookie"] = Self.cookieHeader(token, secure: request.headers["x-forwarded-proto"] == "https")
            hub.refresh()
            return response
        case .wrongCode: return .error(403, "That code isn’t right — check the Mac and try again")
        case .locked: return .error(429, "Too many wrong codes — start pairing again on the Mac")
        case .noOffer: return .error(410, "Pairing isn’t open on the Mac (or it timed out) — start it again there")
        }
    }

    /// A year, this site only, out of scripts' reach.
    static func cookieHeader(_ token: String, secure: Bool) -> String {
        "\(cookieName)=\(token); Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict" + (secure ? "; Secure" : "")
    }

    // MARK: Commands

    fileprivate struct SendBody: Decodable {
        struct Image: Decodable { let name: String?; let mimeType: String; let data: String }
        let text: String?
        let images: [Image]?
        /// The page's id for this message (its retry sends the same one).
        let client: String?
        /// Files mentioned (`@path`), in the chat's folder.
        let files: [String]?
        /// Send even while another app is mid-turn in the conversation.
        let anyway: Bool?
    }
    private struct DraftBody: Decodable { let text: String; let by: String }
    private struct CompleteBody: Decodable { let token: String }
    private struct PermissionBody: Decodable { let permission: String; let option: String? }
    private struct QuestionBody: Decodable { let question: String; let action: String; let content: [String: JSONValue]? }
    private struct BrowserBody: Decodable { let allow: Bool }
    private struct NetworkBody: Decodable { let request: String; let answer: String }
    private struct UnqueueBody: Decodable { let id: String; let edit: Bool? }
    private struct ModeBody: Decodable { let mode: String }
    private struct ModelBody: Decodable { let model: String }
    private struct EffortBody: Decodable { let effort: String }
    private struct WorkingOnBody: Decodable {
        enum Action: String, Decodable { case show, hide, rename, unlock }
        let action: Action
        let text: String?
    }

    private func command(_ name: String, session id: UUID, body: Data) -> HTTPServer.Response {
        Self.command(name, body: body, sends: hub.sends) { [hub] () throws(RemoteHub.CommandError) in try hub.chatToDrive(id) }
    }

    /// A command, decoded and run on `chat` — a device's POST, or the page in
    /// Sandshell's own window (`onMac`: it may run `&` commands); a send is
    /// answered once per page's message id (`sends`). `attached`: what the
    /// window holds for this message (`ChatWebTranscript.attach`).
    static func command(_ name: String, body: Data, sends: RemoteHub.SendLog = RemoteHub.SendLog(), onMac: Bool = false,
                        attached: [ChatAttachment] = [], chat: () throws(RemoteHub.CommandError) -> ChatSession) -> HTTPServer.Response {
        func decode<T: Decodable>(_ type: T.Type) -> T? { try? JSONDecoder().decode(type, from: body) }
        do throws(RemoteHub.CommandError) {
            let chat = try chat()
            switch name {
            case "send":
                guard let b = decode(SendBody.self) else { return .error(400, "Expected {text, images}") }
                var images: [ChatAttachment] = []
                for (i, image) in (b.images ?? []).enumerated() {
                    guard image.mimeType.hasPrefix("image/"), let data = Data(base64Encoded: image.data) else {
                        return .error(415, "Only images can be attached")
                    }
                    images.append(ChatAttachment(kind: .image(data: data, mimeType: image.mimeType,
                                                              name: image.name ?? "Image \(i + 1)")))
                }
                let attachments = images + attached + RemoteHub.mentioned(b.files ?? [], in: chat)
                let sent = try sends.send(chat, text: b.text ?? "", images: attachments, client: b.client, onMac: onMac,
                                          anyway: b.anyway ?? false)
                // Gone: the draft too, if this was it (the page's own word for it may not arrive).
                if chat.draft.text.trimmingCharacters(in: .whitespacesAndNewlines) == b.text {
                    chat.setDraft("", by: chat.draft.by)
                }
                return .json(sent)
            case "draft":
                guard let b = decode(DraftBody.self), b.text.count <= ChatSession.draftLimit,
                      b.by != ChatDraftText.mac, b.by != ChatDraftText.window else { return .error(400, "Expected {text, by}") }
                chat.setDraft(b.text, by: b.by)
            case "cancel":
                chat.cancel()
            case "permission":
                guard let b = decode(PermissionBody.self) else { return .error(400, "Expected {permission, option}") }
                try RemoteHub.answerPermission(chat, permission: b.permission, option: b.option)
            case "question":
                guard let b = decode(QuestionBody.self), let answer = RemoteWire.answer(b.action, content: b.content) else {
                    return .error(400, "Expected {question, action, content}")
                }
                try RemoteHub.answerQuestion(chat, question: b.question, answer: answer, onMac: onMac)
            case "browser":
                guard let b = decode(BrowserBody.self) else { return .error(400, "Expected {allow}") }
                try RemoteHub.answerBrowser(chat, allow: b.allow, onMac: onMac)
            case "network":
                guard let b = decode(NetworkBody.self) else { return .error(400, "Expected {request, answer}") }
                try RemoteHub.answerNetwork(chat, request: b.request, answer: b.answer, onMac: onMac)
            case "sendAgain":
                return .json(try RemoteHub.sendAgain(chat))
            case "reconnect":
                try RemoteHub.reconnect(chat)
            case "unqueue":
                guard let b = decode(UnqueueBody.self) else { return .error(400, "Expected {id, edit}") }
                return .json(try RemoteHub.unqueue(chat, id: b.id, editing: b.edit ?? false, onMac: onMac))
            case "mode":
                guard let b = decode(ModeBody.self) else { return .error(400, "Expected {mode}") }
                try RemoteHub.setMode(chat, mode: b.mode)
            case "model":
                guard let b = decode(ModelBody.self) else { return .error(400, "Expected {model}") }
                try RemoteHub.setModel(chat, model: b.model)
            case "claudeModel":
                guard let b = decode(ModelBody.self) else { return .error(400, "Expected {model}") }
                try RemoteHub.pickClaudeModel(chat, model: b.model)
            case "claudeEffort":
                guard let b = decode(EffortBody.self) else { return .error(400, "Expected {effort}") }
                try RemoteHub.pickClaudeEffort(chat, effort: b.effort)
            case "workingOn":
                guard let b = decode(WorkingOnBody.self) else { return .error(400, "Expected {action}") }
                switch b.action {
                case .show, .hide: chat.workingOn.setHidden(b.action == .hide)
                case .rename: chat.workingOn.rename(b.text ?? "")
                case .unlock: chat.workingOn.unlock()
                }
            default:
                return .error(404, "No such command")
            }
        } catch {
            return switch error {
            case .notFound: .error(404, "No such session, or Remote Control is off for it")
            case .closed: .error(409, "The chat is closed")
            case .stale: .error(409, "That isn’t being asked any more")
            case .invalid(let why): .error(400, why)
            case .busy(let app): .json(["error": .string("\(app) is still working in this conversation"), "busy": .string(app)] as JSONValue,
                                       status: 409)
            }
        }
        return .json(["ok": true])
    }

    /// What a `/…` (the agent's commands) or `@…` (the chat folder's files)
    /// being typed could be, as the window's composer finds it.
    static func complete(_ token: String, in chat: ChatSession) async -> HTTPServer.Response {
        let query = String(token.dropFirst())
        let items: [RemoteWire.Completion] = switch token.first {
        case "/":
            ChatSession.Command.matches(chat.commands, query: query).map {
                .init(kind: "command", value: $0.name, title: "/" + $0.name, detail: $0.detail)
            }
        case "@":
            await WorkspaceFileIndex.shared.search(under: chat.workdir, query: query).map {
                .init(kind: "file", value: $0, title: ($0 as NSString).lastPathComponent,
                      detail: ($0 as NSString).deletingLastPathComponent)
            }
        default: []
        }
        return .json(["items": items])
    }

    // MARK: Files

    /// The web client's folder: the bundle's, or (DEBUG) `SandshellRemoteWebRoot`
    /// — the checkout's `remote/web`, to edit it without rebuilding.
    var webRoot: URL? { Self.webRoot }

    static var webRoot: URL? {
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "SandshellRemoteWebRoot") {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        #endif
        return Bundle.main.resourceURL?.appending(path: "remote/web", directoryHint: .isDirectory)
    }

    private func file(_ request: HTTPServer.Request) -> HTTPServer.Response {
        guard request.method == "GET" || request.method == "HEAD" else { return .error(405, "Method not allowed") }
        guard let root = webRoot?.standardizedFileURL else { return .error(404, "No web client") }
        var path = request.path
        // The client routes these itself.
        if ["/", "/check", "/pair"].contains(path) || path.hasPrefix("/s/") { path = "/index.html" }
        let url = root.appending(path: String(path.dropFirst())).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/"), let data = try? Data(contentsOf: url) else {
            return .error(404, "Not found")
        }
        return HTTPServer.Response(status: 200, headers: ["Content-Type": Self.contentType(url.pathExtension),
                                                          "Cache-Control": "no-cache"],
                                   body: request.method == "HEAD" ? Data() : data)
    }

    static func contentType(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html": "text/html; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "json", "webmanifest": "application/json"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "ico": "image/x-icon"
        default: "application/octet-stream"
        }
    }

    /// An image's type from its first bytes.
    static func imageType(_ data: Data) -> String {
        let b = [UInt8](data.prefix(12))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if b.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
        if b.count >= 12, b[0...3] == [0x52, 0x49, 0x46, 0x46], b[8...11] == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
        return "application/octet-stream"
    }
}
