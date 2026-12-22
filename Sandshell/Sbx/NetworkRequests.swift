import AppKit
import Combine

/// A sandbox waiting to reach a host: sbx's network policy (Balanced or
/// Locked Down) refused a request no rule decides, told the sandbox
/// "Approval required for <host>" (a 403), and left this approval pending
/// (`sbx policy approval ls`). The agent's retries get through once it's
/// allowed; until someone answers they're all refused.
struct NetworkRequest: Equatable, Identifiable, Sendable {
    /// The approval's id (`network:…`), for `sbx policy approval respond`.
    var id: String
    /// The sandbox that asked.
    var sandbox: String
    /// What it asked for, as sbx puts it: `host:port`, or for an HTTP rule
    /// `GET host:port/path`.
    var target: String
    /// sbx's detail ("Protocol: TCP Resource type: domain approval required by policy …").
    var detail: String
    /// The answers sbx offers (`allow`, `dismiss`).
    var options: [Option]
    /// When sbx first refused it (`created_at`).
    var createdAt: Date? = nil

    struct Option: Equatable, Sendable {
        var id: String
        var label: String
    }

    /// `host:port`, without an HTTP method or path: what an Allow Everywhere rule names.
    var destination: String {
        var text = target.trimmingCharacters(in: .whitespaces)
        if let space = text.firstIndex(of: " "), text[..<space].allSatisfy({ $0.isUppercase }) {
            text = String(text[text.index(after: space)...]).trimmingCharacters(in: .whitespaces)
        }
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        return text
    }

    /// The host as people say it: `huggingface.co` (443 left off), `localhost:5173`.
    var host: String {
        let destination = destination
        for port in [":443", ":80"] where destination.hasSuffix(port) {
            return String(destination.dropLast(port.count))
        }
        return destination
    }

    /// sbx's detail on one line ("Protocol: TCP · Resource type: domain · no matching allow rule (default deny)").
    var summary: String {
        detail.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Whether sbx lets it be answered with `option`; an approval that lists
    /// no options is taken to have sbx's two.
    func offers(_ option: String) -> Bool {
        options.isEmpty ? ["allow", "dismiss"].contains(option) : options.contains { $0.id == option }
    }
}

extension NetworkRequest {
    /// `sbx policy approval ls --json`, or its table when JSON isn't what came
    /// back; nil when neither reads as a list of approvals.
    static func parse(_ text: String) -> [NetworkRequest]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        if trimmed.first == "[" || trimmed.first == "{" {
            guard let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
            return parse(json: json)
        }
        return parse(table: trimmed)
    }

    /// The JSON's approvals: a bare array, or one under a key of its object.
    /// Field names are taken loosely (sbx's docs don't give them).
    static func parse(json: Any) -> [NetworkRequest]? {
        let list: [Any]
        if let array = json as? [Any] {
            list = array
        } else if let object = json as? [String: Any] {
            if object.isEmpty { return [] }
            let keys = ["approvals", "pending", "items", "data", "results"]
            guard let found = keys.lazy.compactMap({ object[$0] }).first else {
                // One approval on its own.
                return request(from: object).map { [$0] } ?? (object.values.contains { $0 is [Any] } ? nil : [])
            }
            if found is NSNull { return [] }
            guard let array = found as? [Any] else { return nil }
            list = array
        } else {
            return nil
        }
        return list.compactMap { ($0 as? [String: Any]).flatMap(request(from:)) }
    }

    private static func string(_ object: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            switch object[key] {
            case let text as String where !text.isEmpty: return text
            case let number as NSNumber: return number.stringValue
            case let nested as [String: Any]:
                if let name = string(nested, ["name", "id", "title"]) { return name }
            default: continue
            }
        }
        return nil
    }

    private static func request(from object: [String: Any]) -> NetworkRequest? {
        guard let id = string(object, ["id", "approval_id", "approvalId", "ID", "approval"]) else { return nil }
        let sandbox = string(object, ["sandbox", "sandbox_name", "sandboxName", "sandbox_id", "sandboxId"]) ?? ""
        var target = string(object, ["title", "target", "destination", "resource"]) ?? ""
        if target.isEmpty, let host = string(object, ["host", "domain"]) {
            target = string(object, ["port"]).map { "\(host):\($0)" } ?? host
        }
        guard !target.isEmpty else { return nil }
        var detail = string(object, ["detail", "details", "description", "reason", "message"]) ?? ""
        if detail.isEmpty, let lines = object["detail"] as? [String] { detail = lines.joined(separator: " ") }
        return NetworkRequest(id: id, sandbox: sandbox, target: target, detail: detail, options: options(object["options"]),
                              createdAt: string(object, ["created_at", "createdAt", "created"]).flatMap(date))
    }

    /// `2026-12-21T10:54:19.742948-08:00` (any digits of a second, or none).
    static func date(_ text: String) -> Date? {
        let whole = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return try? Date(whole, strategy: .iso8601)
    }

    /// `[{"id": "allow", "label": "Allow"}]`, `["allow", "dismiss"]` or
    /// `"allow (Allow), dismiss (Dismiss)"`.
    static func options(_ value: Any?) -> [Option] {
        switch value {
        case let list as [Any]:
            return list.compactMap { item in
                if let id = item as? String { return Option(id: id, label: id.capitalized) }
                guard let object = item as? [String: Any], let id = string(object, ["id", "option", "value", "name"]) else { return nil }
                return Option(id: id, label: string(object, ["label", "title", "name", "description"]) ?? id.capitalized)
            }
        case let text as String:
            return text.split(separator: ",").compactMap { part in
                let part = part.trimmingCharacters(in: .whitespaces)
                guard !part.isEmpty else { return nil }
                if let open = part.firstIndex(of: "("), part.hasSuffix(")") {
                    let id = part[..<open].trimmingCharacters(in: .whitespaces)
                    let label = part[part.index(after: open)..<part.index(before: part.endIndex)]
                    return Option(id: id, label: String(label))
                }
                return Option(id: part, label: part.capitalized)
            }
        default:
            return []
        }
    }

    /// The table (`APPROVAL  SANDBOX  TITLE  DETAIL  OPTIONS`), its columns
    /// where the header's start.
    static func parse(table: String) -> [NetworkRequest]? {
        let lines = table.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard let headerIndex = lines.firstIndex(where: { $0.hasPrefix("APPROVAL") }) else {
            // "No pending approvals" and the like.
            let none = ["no pending", "no approvals", "no network approvals"]
            return lines.contains { line in none.contains { line.localizedCaseInsensitiveContains($0) } } ? [] : nil
        }
        let header = lines[headerIndex]
        let names = ["APPROVAL", "SANDBOX", "TITLE", "DETAIL", "OPTIONS"]
        let starts = names.map { name in header.range(of: name).map { header.distance(from: header.startIndex, to: $0.lowerBound) } }
        guard starts.allSatisfy({ $0 != nil }) else { return nil }
        let offsets = starts.compactMap(\.self)
        func column(_ line: String, _ i: Int) -> String {
            let chars = Array(line)
            let from = min(offsets[i], chars.count)
            let to = i + 1 < offsets.count ? min(offsets[i + 1], chars.count) : chars.count
            return String(chars[from..<max(from, to)]).trimmingCharacters(in: .whitespaces)
        }
        return lines[(headerIndex + 1)...].compactMap { line in
            let id = column(line, 0)
            let target = column(line, 2)
            guard !id.isEmpty, !target.isEmpty else { return nil }
            return NetworkRequest(id: id, sandbox: column(line, 1), target: target,
                                  detail: column(line, 3), options: options(column(line, 4)))
        }
    }
}

/// How a person answered a network request.
enum NetworkAnswer: Equatable, Sendable {
    /// This sandbox, this destination (sbx's `allow`).
    case allow
    /// Every sandbox on this Mac: a global `sbx policy allow network` rule,
    /// then each sandbox's request for it answered `allow`.
    case allowEverywhere
    /// No sandbox, ever: a global `sbx policy deny network` rule, then each
    /// sandbox's request for it dismissed (telemetry, ads).
    case blockEverywhere
    /// Still blocked; sbx asks again on its next try (`dismiss`).
    case dismiss
}

/// Every sandbox's pending network requests on this Mac, for the chats in
/// their sandboxes, the sidebar, the menu bar, notifications and the Network
/// Requests window. One for the app: approvals aren't any window's.
@MainActor
final class NetworkRequests: ObservableObject {
    static let shared = NetworkRequests()

    /// Waiting, oldest first (as sbx lists them).
    @Published private(set) var pending: [NetworkRequest] = []
    /// When Sandshell first saw each (by id), for "2m ago".
    private(set) var firstSeen: [String: Date] = [:]
    /// Ids being answered: out of `pending` until sbx has them.
    private var answering: Set<String> = []
    private var poller: Task<Void, Never>?
    /// Ids already notified (a dismissed one that's asked again comes back with
    /// the same id and is notified again once it's gone and back).
    private var notified: Set<String> = []

    /// How often to look while sbx answers, and after it fails.
    static let interval: Duration = .seconds(4)
    static let failedInterval: Duration = .seconds(60)

    /// Look every few seconds for as long as Sandshell runs.
    func start() {
        guard poller == nil, !AppDelegate.isHostingTests else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                let ok = await self?.refresh() ?? false
                try? await Task.sleep(for: ok ? Self.interval : Self.failedInterval)
            }
        }
    }

    /// Ask sbx now; false when it couldn't say (an older sbx, no daemon).
    @discardableResult
    func refresh() async -> Bool {
        guard let found = await SbxClient.shared.networkRequests() else { return false }
        update(found)
        return true
    }

    /// The pending list, from sbx's, notifying the new ones.
    func update(_ found: [NetworkRequest], now: Date = .now) {
        let shown = found.filter { !answering.contains($0.id) }
        let ids = Set(shown.map(\.id))
        for request in shown where firstSeen[request.id] == nil { firstSeen[request.id] = request.createdAt ?? now }
        firstSeen = firstSeen.filter { ids.contains($0.key) }
        for gone in notified.subtracting(ids) { NotificationManager.shared.withdrawNetworkRequest(id: gone) }
        notified.formIntersection(ids)
        for request in shown where !notified.contains(request.id) {
            // One notification per host: the same one asked in another sandbox is already up.
            let told = shown.contains { notified.contains($0.id) && $0.destination == request.destination }
            notified.insert(request.id)
            if !told, Self.notifies { NotificationManager.shared.sendNetworkRequest(request) }
        }
        if shown != pending { pending = shown }
    }

    /// A notification for each new request while Sandshell isn't in front
    /// (in front, the chat's card and the sidebar say it).
    private static var notifies: Bool { !NSApp.isActive && !AutomatedRun.isActive && !AppDelegate.isHostingTests }

    /// The ones from `sandbox`.
    func pending(in sandbox: String) -> [NetworkRequest] { pending.filter { $0.sandbox == sandbox } }

    func request(id: String) -> NetworkRequest? { pending.first { $0.id == id } }

    /// The requests an answer settles: an everywhere answer, every sandbox's
    /// for the same destination; else just this one.
    func settled(by answer: NetworkAnswer, for request: NetworkRequest) -> [NetworkRequest] {
        switch answer {
        case .allow, .dismiss: [request]
        case .allowEverywhere, .blockEverywhere:
            [request] + pending.filter { $0.id != request.id && $0.destination == request.destination }
        }
    }

    /// Answer `request`; nil when sbx took it, else what went wrong.
    @discardableResult
    func answer(_ request: NetworkRequest, _ answer: NetworkAnswer) async -> String? {
        let settled = settled(by: answer, for: request)
        let ids = Set(settled.map(\.id))
        answering.formUnion(ids)
        pending.removeAll { ids.contains($0.id) }
        for id in ids { NotificationManager.shared.withdrawNetworkRequest(id: id) }
        defer { answering.subtract(ids) }
        do {
            switch answer {
            case .allow:
                try await SbxClient.shared.respondToNetworkRequest(request.id, option: "allow")
            case .dismiss:
                try await SbxClient.shared.respondToNetworkRequest(request.id, option: "dismiss")
            case .allowEverywhere:
                try await SbxClient.shared.allowNetwork(request.destination, sandbox: nil)
                // The rule lets their next tries through; answering takes them off sbx's list.
                for each in settled {
                    try? await SbxClient.shared.respondToNetworkRequest(each.id, option: each.offers("allow") ? "allow" : "dismiss")
                }
            case .blockEverywhere:
                try await SbxClient.shared.denyNetwork(request.destination, sandbox: nil)
                for each in settled { try? await SbxClient.shared.respondToNetworkRequest(each.id, option: "dismiss") }
            }
            Log.info(.sbx, "network request \(request.target) from '\(request.sandbox)': \(answer)")
            await refresh()
            return nil
        } catch {
            await refresh()
            return error.localizedDescription
        }
    }

    /// `answer`, telling the person if sbx wouldn't take it.
    func answerAndTell(_ request: NetworkRequest, _ answer: NetworkAnswer, in window: NSWindow? = nil) {
        Task {
            guard let problem = await self.answer(request, answer) else { return }
            Alerts.inform("Couldn’t answer \(request.host)", problem, style: .warning, in: window)
        }
    }

    /// The question a request asks, in a sentence: "Allow agate to reach huggingface.co?"
    static func question(_ request: NetworkRequest) -> String {
        "Allow “\(request.sandbox)” to reach \(request.host)?"
    }

    /// Why it's asked, for cards and notifications.
    static let explanation = "Its sandbox only lets through hosts a rule allows, so the request was refused. "
        + "Allow it and the agent gets through the next time it tries."
}
