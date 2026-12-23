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

    /// `host:port`, without an HTTP method or path: what a rule for it names.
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

/// How a person answered a network request: allow or block, in the sandbox
/// that asked or in all of them. Every place that asks offers these, in these words.
enum NetworkAnswer: String, Codable, CaseIterable, Sendable {
    /// The sandbox that asked, from now on (a `sbx policy deny network --sandbox` rule).
    case block
    /// The sandbox that asked, from now on (sbx's `allow`, which records a rule for it).
    case allow
    /// The sandbox that asked, for `NetworkAllowance.duration`. sbx has no such
    /// allow, and refuses a request before anyone is asked, so there's no
    /// letting just that one through: Sandshell adds a rule and takes it back.
    case allowForNow
    /// Every sandbox on this Mac: a global `sbx policy deny network` rule (telemetry, ads).
    case blockEverywhere
    /// Every sandbox on this Mac: a global `sbx policy allow network` rule.
    case allowEverywhere

    /// Whether it's for every sandbox, not just the one that asked.
    var isEverywhere: Bool { self == .allowEverywhere || self == .blockEverywhere }

    /// The answer in full: "Block in “agate”", or "Block in This Sandbox" with no name.
    func title(sandbox: String? = nil) -> String {
        let here = sandbox.map { "“\($0)”" } ?? "This Sandbox"
        return switch self {
        case .block: "Block in \(here)"
        case .allow: "Allow in \(here)"
        case .allowForNow: "Allow in \(here) for 1 Hour"
        case .blockEverywhere: "Block in All Sandboxes"
        case .allowEverywhere: "Allow in All Sandboxes"
        }
    }

    /// The answer beside its scope.
    var verb: String {
        switch self {
        case .block, .blockEverywhere: "Block"
        case .allow, .allowEverywhere: "Allow"
        case .allowForNow: "Allow for 1 Hour"
        }
    }

    /// What it does, for a tooltip.
    func explanation(_ request: NetworkRequest) -> String {
        switch self {
        case .block: "“\(request.sandbox)” can’t reach \(request.destination), and doesn’t ask again"
        case .allow: "“\(request.sandbox)” can reach \(request.destination) from now on"
        case .allowForNow: "“\(request.sandbox)” can reach \(request.destination) for an hour, then has to ask again"
        case .blockEverywhere: "No sandbox on this Mac can reach \(request.destination), and none asks again"
        case .allowEverywhere: "Every sandbox on this Mac can reach \(request.destination) from now on"
        }
    }
}

extension NetworkRequest {
    /// The answers it can be given, the sandbox's own first. Not allowing it
    /// there when sbx won't (an organization's rule); and an hour only for a
    /// whole host, since that's what its rule would open.
    var answers: [NetworkAnswer] {
        let wholeHost = target.trimmingCharacters(in: .whitespaces) == destination
        return NetworkAnswer.allCases.filter { answer in
            switch answer {
            case .allow: offers("allow")
            case .allowForNow: offers("allow") && wholeHost
            case .block, .blockEverywhere, .allowEverywhere: true
            }
        }
    }
}

/// A host a sandbox may reach for now: a rule of Sandshell's, to be taken back.
struct NetworkAllowance: Codable, Equatable, Sendable {
    var sandbox: String
    /// `host:port`.
    var destination: String
    var until: Date

    static let duration: TimeInterval = 60 * 60
}

/// The allowances still to take back, kept across launches so one always is
/// (at the next launch, when Sandshell wasn't running at the time).
struct NetworkAllowances {
    var defaults: UserDefaults = .standard
    private static let key = "networkAllowances"

    var all: [NetworkAllowance] {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([NetworkAllowance].self, from: $0) } ?? []
    }

    func expired(at now: Date = .now) -> [NetworkAllowance] { all.filter { $0.until <= now } }

    /// The hosts `sandbox` may reach only for now.
    func destinations(in sandbox: String) -> Set<String> {
        Set(all.filter { $0.sandbox == sandbox }.map(\.destination))
    }

    /// Note one, in place of an earlier one for the same host.
    func add(_ allowance: NetworkAllowance) {
        save(all.filter { !($0.sandbox == allowance.sandbox && $0.destination == allowance.destination) } + [allowance])
    }

    /// Forget one; whether there was one.
    @discardableResult
    func remove(sandbox: String, destination: String) -> Bool {
        let before = all
        let left = before.filter { !($0.sandbox == sandbox && $0.destination == destination) }
        if left.count != before.count { save(left) }
        return left.count != before.count
    }

    private func save(_ allowances: [NetworkAllowance]) {
        defaults.set(try? JSONEncoder().encode(allowances), forKey: Self.key)
    }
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
                if ok { await self?.endAllowances() }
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

    /// The requests an answer settles: every one for the same destination, in
    /// all sandboxes or the one that asked; sbx's `allow`, just this one.
    func settled(by answer: NetworkAnswer, for request: NetworkRequest) -> [NetworkRequest] {
        switch answer {
        case .allow: [request]
        case .block, .allowForNow, .allowEverywhere, .blockEverywhere:
            [request] + pending.filter {
                $0.id != request.id && $0.destination == request.destination
                    && (answer.isEverywhere || $0.sandbox == request.sandbox)
            }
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
        let allowances = NetworkAllowances()
        // Once a rule decides it, dismissing only takes the request off sbx's
        // list (its `allow` would record a rule that lasts).
        func dismissAll() async {
            for each in settled { try? await SbxClient.shared.respondToNetworkRequest(each.id, option: "dismiss") }
        }
        do {
            switch answer {
            case .allow:
                try await SbxClient.shared.respondToNetworkRequest(request.id, option: "allow")
                allowances.remove(sandbox: request.sandbox, destination: request.destination)   // it lasts now
            case .allowForNow:
                // Noted first: a rule nobody remembers would last.
                allowances.add(NetworkAllowance(sandbox: request.sandbox, destination: request.destination,
                                                until: .now + NetworkAllowance.duration))
                do {
                    try await SbxClient.shared.allowNetwork(request.destination, sandbox: request.sandbox)
                } catch {
                    allowances.remove(sandbox: request.sandbox, destination: request.destination)
                    throw error
                }
                await dismissAll()
            case .block:
                // sbx refuses a rule while the sandbox has the opposite one.
                if allowances.destinations(in: request.sandbox).contains(request.destination),
                   await SbxClient.shared.endNetworkAllowance(request.destination, sandbox: request.sandbox) {
                    allowances.remove(sandbox: request.sandbox, destination: request.destination)
                }
                try await SbxClient.shared.denyNetwork(request.destination, sandbox: request.sandbox)
                await dismissAll()
            case .allowEverywhere:
                try await SbxClient.shared.allowNetwork(request.destination, sandbox: nil)
                // The rule lets their next tries through; answering takes them off sbx's list.
                for each in settled {
                    try? await SbxClient.shared.respondToNetworkRequest(each.id, option: each.offers("allow") ? "allow" : "dismiss")
                }
            case .blockEverywhere:
                try await SbxClient.shared.denyNetwork(request.destination, sandbox: nil)
                await dismissAll()
            }
            Log.info(.sbx, "network request \(request.target) from '\(request.sandbox)': \(answer)")
            await refresh()
            return nil
        } catch {
            await refresh()
            return error.localizedDescription
        }
    }

    /// Take back the allowances whose time is up; one sbx won't take back now
    /// is tried again a minute later.
    private func endAllowances(now: Date = .now) async {
        guard now >= nextEnding else { return }
        let allowances = NetworkAllowances()
        for each in allowances.expired(at: now) {
            if await SbxClient.shared.endNetworkAllowance(each.destination, sandbox: each.sandbox) {
                allowances.remove(sandbox: each.sandbox, destination: each.destination)
                Log.info(.sbx, "the hour's allowance for \(each.destination) in '\(each.sandbox)' is over")
            } else {
                nextEnding = now + 60
            }
        }
    }
    private var nextEnding = Date.distantPast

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

// MARK: - The rules (Settings ▸ Network)

/// One host of one of sbx's network rules (`sbx policy ls --json`).
struct NetworkRule: Equatable, Sendable {
    /// Who set it: you (by hand or answering a request), a kit (or an app),
    /// your organization, or sbx itself (the preset's list).
    enum Source: Sendable { case yours, kit, organization, builtIn }

    /// The host as the rule has it: `huggingface.co:443`, `**.example.com`.
    var resource: String
    /// The sandbox it's for; nil: all of them.
    var sandbox: String?
    var blocks = false
    var source = Source.yours
    /// Only for some HTTP requests, or only UDP: it doesn't settle the host.
    var isPartial = false

    /// Every active network rule on this Mac, a host each; nil when it can't be read.
    static func parse(_ json: String) -> [NetworkRule]? {
        guard let start = json.firstIndex(of: "{"),
              let object = try? JSONSerialization.jsonObject(with: Data(json[start...].utf8)) as? [String: Any] else { return nil }
        guard let rules = object["rules"] as? [[String: Any]] else { return object["rules"] is NSNull ? [] : nil }
        return rules.flatMap { rule -> [NetworkRule] in
            func text(_ key: String, in object: [String: Any]? = nil) -> String { ((object ?? rule)[key] as? String ?? "").lowercased() }
            func says(_ key: String) -> Bool {
                (rule[key] as? [Any]).map { !$0.isEmpty } ?? (rule[key] as? String).map { !$0.isEmpty } ?? false
            }
            let type = text("resource_type")
            guard ["network", "http"].contains(type), ["active", ""].contains(text("status")) else { return [] }
            // `sandbox:<name>` (as it's spelled, not lowercased); every sandbox's are `global` / `all`.
            let sandbox = ["scope", "applies_to"].lazy.compactMap { rule[$0] as? String }
                .first { $0.hasPrefix("sandbox:") }.map { String($0.dropFirst("sandbox:".count)) }
            let created = text("created_via", in: rule["provenance"] as? [String: Any]), origin = text("origin")
            let source: Source = origin == "org" || ["org", "remote"].contains(text("layer")) ? .organization
                : origin == "kit" || created == "provisioned" ? .kit
                : created == "default" ? .builtIn : .yours
            // The preset's `default-deny-all` is what happens when no rule decides,
            // never a block: any allow beats it. One you made for every host is a block.
            let isFallback = text("decision") == "deny" && (
                ["name", "id", "policy_name", "policy_id"].contains { text($0).contains("default-deny") }
                    || !["org", "kit"].contains(origin) && source != .organization && !["added", "approval"].contains(created))
            let actions = (rule["actions"] as? [String] ?? []).map { $0.lowercased() }
            let isPartial = type == "http" || ["methods", "method", "paths", "path", "query"].contains(where: says)
                || !actions.isEmpty && !actions.contains("net:connect:tcp")
            return (rule["resources"] as? [String] ?? []).filter { !(isFallback && isEveryHost($0)) }.map {
                NetworkRule(resource: $0, sandbox: sandbox, blocks: text("decision") == "deny", source: source, isPartial: isPartial)
            }
        }
    }

    /// The host without the port everyone means (443), so `x.com` and
    /// `x.com:443` are one row.
    static func key(_ resource: String) -> String {
        let text = resource.trimmingCharacters(in: .whitespaces).lowercased()
        return text.hasSuffix(":443") ? String(text.dropLast(4)) : text
    }
    var key: String { Self.key(resource) }
    static func isPattern(_ resource: String) -> Bool { resource.contains("*") }
    private static func isEveryHost(_ resource: String) -> Bool { ["**", "*"].contains(split(resource).0) }

    /// Whether a rule for `pattern` counts for `host` (another rule's host, or
    /// one that was called): `**` is every host, `**.x` anything under x, `*.x`
    /// one name under it; with no port, any port.
    static func covers(_ pattern: String, _ host: String) -> Bool {
        let (name, port) = split(pattern), (called, calledPort) = split(host)
        guard port == nil || port == calledPort || (port == "443" && calledPort == nil && key(pattern) == key(host)) else { return false }
        if name == called || name == "**" { return true }
        if name.hasPrefix("**.") { return called.hasSuffix(name.dropFirst(2)) }
        if name.hasPrefix("*."), called.hasSuffix(name.dropFirst(1)) {
            let under = called.dropLast(name.count - 1)
            return !under.isEmpty && !under.contains(".") && under != "**"
        }
        return false
    }

    /// `host:port` in two; an IPv6 address or none has no port.
    private static func split(_ resource: String) -> (String, String?) {
        let text = resource.trimmingCharacters(in: .whitespaces).lowercased()
        guard let colon = text.lastIndex(of: ":"), text[..<colon].last == "]" || !text[..<colon].contains(":") else { return (text, nil) }
        let port = text[text.index(after: colon)...]
        return port.isEmpty || !port.allSatisfy(\.isNumber) ? (text, nil) : (String(text[..<colon]), String(port))
    }

    /// The host someone typed (or pasted, an address and all), or nil for
    /// what sbx wouldn't take.
    static func host(typed: String) -> String? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        guard !text.isEmpty, text != "*", !text.hasPrefix("-"),
              !text.contains(where: { $0.isWhitespace || $0 == "," }) else { return nil }
        return text
    }
}

/// How many times a host was called from a sandbox, as sbx has counted
/// (`sbx policy log --json`: from its first call there to its last).
struct NetworkCalls: Equatable, Sendable {
    var letThrough = 0
    var refused = 0
    var first: Date?
    var last: Date?

    var total: Int { letThrough + refused }

    static func + (a: NetworkCalls, b: NetworkCalls) -> NetworkCalls {
        NetworkCalls(letThrough: a.letThrough + b.letThrough, refused: a.refused + b.refused,
                     first: [a.first, b.first].compactMap(\.self).min(), last: [a.last, b.last].compactMap(\.self).max())
    }

    /// One host called from one sandbox.
    struct Entry: Equatable, Sendable {
        var sandbox: String
        var host: String
        var calls: NetworkCalls
    }

    static func parse(_ json: String) -> [Entry]? {
        guard let start = json.firstIndex(of: "{"),
              let object = try? JSONSerialization.jsonObject(with: Data(json[start...].utf8)) as? [String: Any],
              object["allowed"] != nil || object["blocked"] != nil else { return nil }
        func entries(_ key: String, refused: Bool) -> [Entry] {
            (object[key] as? [[String: Any]] ?? []).compactMap { entry in
                guard let sandbox = entry["sandbox_id"] as? String, let host = entry["host"] as? String,
                      // `<further blocked attempts>` is no host, and opening a page on the Mac no call.
                      !host.isEmpty, !host.hasPrefix("<"), entry["proxy_type"] as? String != "browser-open" else { return nil }
                let count = (entry["count"] as? NSNumber)?.intValue ?? 1
                return Entry(sandbox: sandbox, host: host,
                             calls: NetworkCalls(letThrough: refused ? 0 : count, refused: refused ? count : 0,
                                                 first: (entry["first_seen"] as? String).flatMap(NetworkRequest.date),
                                                 last: (entry["last_seen"] as? String).flatMap(NetworkRequest.date)))
            }
        }
        return entries("allowed", refused: false) + entries("blocked", refused: true)
    }
}

/// Every host that has a rule or was called, by every sandbox.
struct NetworkGrid: Equatable, Sendable {
    enum Section: Int, CaseIterable, Sendable { case yours, called, kits, organization, builtIn }

    struct Row: Identifiable, Equatable, Sendable {
        /// The host, without :443.
        let id: String
        /// As sbx has it, for a rule about it.
        var resource: String
        var section = Section.called
        /// By sandbox.
        var calls: [String: NetworkCalls] = [:]
        /// A pattern's: the hosts called under it.
        var hosts: [Row] = []

        /// From every sandbox.
        var total: NetworkCalls { calls.values.reduce(NetworkCalls(), +) }
    }

    /// What counts for a host in a sandbox (or in all of them).
    struct State: Equatable, Sendable {
        enum Decision: Sendable { case allowed, blocked, none }
        var decision = Decision.none
        /// Its own rule there, if it has one that can be changed or not (a kit's).
        var own: NetworkRule?
        /// It's its own rule that decides (else one for all sandboxes, or a wider one).
        var isOwn = false
        /// Blocked in all sandboxes, so nothing here can allow it.
        var isBlockedForAll = false
    }

    var sandboxes: [String] = []
    var rows: [Row] = []
    private var rules: [NetworkRule] = []

    init() {}

    init(sandboxes: [String], rules: [NetworkRule], calls: [NetworkCalls.Entry]) {
        self.sandboxes = sandboxes
        let known = Set(sandboxes)
        let rules = rules.filter { rule in rule.sandbox.map(known.contains) ?? true }
        self.rules = rules
        var rows: [String: Row] = [:]
        for (key, all) in Dictionary(grouping: rules, by: \.key) {
            let section: Section = all.contains { $0.source == .yours } ? .yours
                : all.contains { $0.source == .organization } ? .organization
                : all.contains { $0.source == .kit } ? .kits : .builtIn
            rows[key] = Row(id: key, resource: all.map(\.resource).max { $0.count < $1.count } ?? key, section: section)
        }
        let whole = rules.filter { !$0.isPartial }
        for (key, entries) in Dictionary(grouping: calls.filter { known.contains($0.sandbox) }, by: { NetworkRule.key($0.host) }) {
            let bySandbox = Dictionary(entries.map { ($0.sandbox, $0.calls) }, uniquingKeysWith: +)
            // Its own row, else under the narrowest rule that covers it, else a row with no rule.
            if rows[key] != nil {
                rows[key]?.calls.merge(bySandbox, uniquingKeysWith: +)
                continue
            }
            var row = Row(id: key, resource: entries[0].host, calls: bySandbox)
            if let rule = whole.filter({ NetworkRule.covers($0.resource, row.resource) }).max(by: { $0.key.count < $1.key.count }),
               let section = rows[rule.key]?.section {
                row.section = section
                rows[rule.key]?.hosts.append(row)
                rows[rule.key]?.calls.merge(bySandbox, uniquingKeysWith: +)
            } else {
                rows[key] = row
            }
        }
        self.rows = rows.values.map { row in
            var row = row
            row.hosts.sort { ($1.total.total, $0.id) < ($0.total.total, $1.id) }
            return row
        }.sorted { $0.id < $1.id }
    }

    /// The rows with `query` in their host (or one under it), a section's together.
    func sections(matching query: String = "", byCalls: Bool) -> [(section: Section, rows: [Row])] {
        let query = query.trimmingCharacters(in: .whitespaces).lowercased()
        let shown = query.isEmpty ? rows : rows.filter { $0.id.contains(query) || $0.hosts.contains { $0.id.contains(query) } }
        return Section.allCases.compactMap { section in
            var rows = shown.filter { $0.section == section }
            if byCalls { rows.sort { ($1.total.total, $0.id) < ($0.total.total, $1.id) } }
            return rows.isEmpty ? nil : (section, rows)
        }
    }

    /// What `row` is in `sandbox`; nil: the rule for all of them.
    func state(of row: Row, in sandbox: String?) -> State {
        let here = rules.filter { $0.sandbox == nil || $0.sandbox == sandbox }
        let own = here.filter { $0.key == row.id && $0.sandbox == sandbox }
        let counting = here.filter { !$0.isPartial && NetworkRule.covers($0.resource, row.resource) }
        var state = State()
        // A block beats any allow, whoever it's from.
        state.decision = counting.contains(where: \.blocks) ? .blocked : counting.isEmpty ? .none : .allowed
        state.own = own.first { $0.blocks && !$0.isPartial } ?? own.first { !$0.isPartial } ?? own.first
        state.isOwn = state.own.map { !$0.isPartial && $0.blocks == (state.decision == .blocked) } ?? false
        state.isBlockedForAll = sandbox != nil && counting.contains { $0.blocks && $0.sandbox == nil }
        return state
    }

    /// Whether every host is let through unless blocked (sbx's Open preset).
    var isOpen: Bool { rules.contains { $0.key == "**" && $0.sandbox == nil && !$0.blocks && !$0.isPartial } }

    /// What to ask sbx for `choice` to hold for `row` in `sandbox`.
    func steps(for row: Row, in sandbox: String?, to choice: NetworkChoice) -> [NetworkRuleStep] {
        let own = rules.filter { $0.key == row.id && $0.sandbox == sandbox && !$0.isPartial && [.yours, .builtIn].contains($0.source) }
        func removing(_ rules: [NetworkRule]) -> [NetworkRuleStep] {
            var seen = Set<String>()
            return rules.filter { seen.insert($0.resource).inserted }.map { .remove($0) }
        }
        // (sbx refuses a rule while the opposite one is there.)
        switch choice {
        case .noRule: return removing(own)
        case .allow, .allowForHour:
            return removing(own.filter(\.blocks)) + (own.contains { !$0.blocks } ? [] : [.allow(row.resource, sandbox: sandbox)])
        case .block:
            return removing(own.filter { !$0.blocks }) + (own.contains(where: \.blocks) ? [] : [.block(row.resource, sandbox: sandbox)])
        }
    }
}

/// What a host can be set to, in one sandbox or all.
enum NetworkChoice: CaseIterable, Sendable { case allow, allowForHour, block, noRule }

enum NetworkRuleStep: Equatable, Sendable {
    case remove(NetworkRule)
    case allow(String, sandbox: String?)
    case block(String, sandbox: String?)

    /// What puts it back.
    var undo: NetworkRuleStep? {
        guard case .remove(let rule) = self else { return nil }
        return rule.blocks ? .block(rule.resource, sandbox: rule.sandbox) : .allow(rule.resource, sandbox: rule.sandbox)
    }
}

/// Settings ▸ Network: every sandbox's rules and calls, read while the pane is
/// open, and changed there.
@MainActor @Observable
final class NetworkRulesModel {
    /// Where it's all read and changed: sbx (tests have their own).
    struct Source {
        var rules: @MainActor () async -> [NetworkRule]?
        var calls: @MainActor () async -> [NetworkCalls.Entry]?
        var sandboxes: @MainActor () async -> [String]?
        var apply: @MainActor (NetworkRuleStep) async throws -> Void
        var allowances = NetworkAllowances()

        static var sbx: Source {
            let client = SbxClient.shared
            return Source(rules: { await client.networkRules() }, calls: { await client.networkCalls() },
                          sandboxes: { try? await client.list().map(\.name) }, apply: { try await client.applyNetworkRule($0) })
        }
    }

    private(set) var grid = NetworkGrid()
    private(set) var allowances: [NetworkAllowance] = []
    private(set) var hasLoaded = false
    /// sbx couldn't say.
    private(set) var failed = false
    /// Being changed: "host sandbox".
    private(set) var changing: Set<String> = []
    private let source: Source

    init(source: Source = .sbx) { self.source = source }

    func load() async {
        let (readRules, readCalls, readSandboxes) = (source.rules, source.calls, source.sandboxes)
        async let rules = readRules()
        async let calls = readCalls()
        async let sandboxes = readSandboxes()
        let (found, called, names) = await (rules, calls, sandboxes)
        hasLoaded = true
        failed = found == nil
        guard let found else { return }
        // (With no list of sandboxes, the ones with a rule.)
        let columns = names ?? Array(Set(found.compactMap(\.sandbox)))
        let grid = NetworkGrid(sandboxes: columns.sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                               rules: found, calls: called ?? [])
        if grid != self.grid { self.grid = grid }
        allowances = source.allowances.all
    }

    /// When the hour a host was allowed for in `sandbox` is over.
    func until(_ row: NetworkGrid.Row, in sandbox: String?) -> Date? {
        allowances.first { $0.sandbox == sandbox && NetworkRule.key($0.destination) == row.id }?.until
    }

    static func changeKey(_ row: NetworkGrid.Row, _ sandbox: String?) -> String { "\(row.id) \(sandbox ?? "*")" }

    /// Set a host in a sandbox (nil: all of them); nil when sbx took it, else
    /// what went wrong, with the rules as they were.
    func set(_ row: NetworkGrid.Row, in sandbox: String?, to choice: NetworkChoice) async -> String? {
        let key = Self.changeKey(row, sandbox)
        changing.insert(key)
        defer { changing.remove(key) }
        let steps = grid.steps(for: row, in: sandbox, to: choice)
        let before = sandbox.flatMap { sandbox in
            source.allowances.all.first { $0.sandbox == sandbox && NetworkRule.key($0.destination) == row.id }
        }
        if let before { source.allowances.remove(sandbox: before.sandbox, destination: before.destination) }
        if choice == .allowForHour, let sandbox {
            // Noted first: a rule nobody remembers would last. (By the name its rule has.)
            let own = grid.state(of: row, in: sandbox).own
            source.allowances.add(NetworkAllowance(sandbox: sandbox, destination: own.map { $0.blocks ? row.resource : $0.resource } ?? row.resource,
                                                   until: .now + NetworkAllowance.duration))
        }
        var done: [NetworkRuleStep] = []
        do {
            for step in steps {
                try await source.apply(step)
                done.append(step)
            }
            await load()
            return nil
        } catch {
            for step in done.reversed() { if let undo = step.undo { try? await source.apply(undo) } }
            if choice == .allowForHour, let sandbox {
                for each in source.allowances.all where each.sandbox == sandbox && NetworkRule.key(each.destination) == row.id {
                    source.allowances.remove(sandbox: sandbox, destination: each.destination)
                }
            }
            if let before { source.allowances.add(before) }
            await load()
            return error.localizedDescription
        }
    }

    /// A rule for a host that may have no row yet.
    func add(_ host: String, in sandbox: String?, to choice: NetworkChoice) async -> String? {
        let key = NetworkRule.key(host)
        let row = grid.rows.lazy.flatMap { [$0] + $0.hosts }.first { $0.id == key }
        return await set(row ?? NetworkGrid.Row(id: key, resource: host), in: sandbox, to: choice)
    }
}
