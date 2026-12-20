import Foundation

/// Where a browser may go. Its pages load from this Mac, so a sandboxed
/// agent's browser could otherwise reach what its sandbox can't: servers on
/// the Mac (Remote Control trusts anything on loopback), the home network,
/// files outside the folder.
enum BrowserReach: Equatable, Sendable {
    /// A chat on this Mac: anywhere, as its agent already can.
    case mac
    /// A sandbox's chat: the public web, files in its folder, and its own
    /// published ports (the sandbox's port → this Mac's).
    case sandbox(root: URL, ports: [Int: Int])

    enum Refusal: Error, Equatable {
        /// A port in the sandbox that isn't published to the Mac.
        case unpublished(Int)
        case privateNetwork(String)
        case outsideFolder
        case scheme(String)

        var message: String {
            switch self {
            case .unpublished(let port):
                "Nothing in your sandbox is published on port \(port), and the browser can't use other servers on this Mac."
            case .privateNetwork(let host):
                "\(host) is on the user's own network, which your sandbox can't reach, so the browser won't either. Ask the user to open it themselves."
            case .outsideFolder: "The browser only opens files inside this folder."
            case .scheme(let scheme): "The browser doesn't open \(scheme): addresses."
            }
        }
    }

    /// The address to load for `url`, or why not: a sandbox's `localhost:5173`
    /// is the port it's published on.
    func resolve(_ url: URL) -> Result<URL, Refusal> {
        let scheme = url.scheme?.lowercased() ?? ""
        switch scheme {
        case "about", "blob", "data": return .success(url)
        case "file":
            guard case .sandbox(let root, _) = self else { return .success(url) }
            let path = url.realPath, base = root.realPath
            return path == base || path.hasPrefix(base + "/") ? .success(URL(filePath: path)) : .failure(.outsideFolder)
        case "http", "https":
            guard case .sandbox(_, let ports) = self else { return .success(url) }
            let host = url.host() ?? ""
            guard BrowserAddress.isPrivate(host: host) else { return .success(url) }
            guard BrowserAddress.isLoopback(host: host) else { return .failure(.privateNetwork(host)) }
            let port = url.port ?? (scheme == "https" ? 443 : 80)
            guard let published = ports[port] ?? (ports.values.contains(port) ? port : nil),
                  var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return .failure(.unpublished(port)) }
            parts.host = "localhost"
            parts.port = published
            return parts.url.map(Result.success) ?? .failure(.unpublished(port))
        default: return .failure(.scheme(scheme))
        }
    }

    /// Whether a page may go to `url` as it stands (a link, a redirect).
    func allows(_ url: URL) -> Bool {
        guard case .success(let to) = resolve(url) else { return false }
        return url.isFileURL || to.port == url.port
    }

    /// WebKit content rules for what a page itself loads (images, scripts,
    /// fetch, frames, sockets): nothing private but the sandbox's own ports.
    /// Nil: no rules. (WebKit's patterns have no `|`, so it's a rule each.)
    var contentRules: String? {
        guard case .sandbox(_, let ports) = self else { return nil }
        let start = #"^[a-z]+://([^/]*@)?"#, end = #"\.?[:/]"#
        let hosts = [#"localhost"#, #"[^/:@]*\.localhost"#, #"[^/:@.]+"#, #"\[.*\]"#,
                     #"[^/:@]*\.local"#, #"[^/:@]*\.internal"#, #"[^/:@]*\.lan"#, #"[^/:@]*\.home\.arpa"#, #"[^/:@]*\.ts\.net"#,
                     #"0\.[0-9.]+"#, #"10\.[0-9.]+"#, #"127\.[0-9.]+"#, #"169\.254\.[0-9.]+"#, #"192\.168\.[0-9.]+"#,
                     #"172\.1[6-9]\.[0-9.]+"#, #"172\.2[0-9]\.[0-9.]+"#, #"172\.3[01]\.[0-9.]+"#,
                     #"100\.6[4-9]\.[0-9.]+"#, #"100\.[7-9][0-9]\.[0-9.]+"#, #"100\.1[01][0-9]\.[0-9.]+"#, #"100\.12[0-7]\.[0-9.]+"#]
        var rules: [[String: [String: String]]] = hosts.map {
            ["trigger": ["url-filter": start + $0 + end], "action": ["type": "block"]]
        }
        for port in Set(ports.values).sorted() {
            rules.append(["trigger": ["url-filter": "^[a-z]+://localhost:\(port)[/?#]"], "action": ["type": "ignore-previous-rules"]])
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
