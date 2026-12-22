import Foundation

/// What was typed in a browser's address field as a page to load, and a
/// page's address in the short form the field and the sidebar show.
/// (Ported from Workbench, MIT, © 2026 Matt Birchler.)
enum BrowserAddress {
    /// The page for what you typed: an address, a file's path, a bare port
    /// (a dev server), or a web search for anything else.
    static func url(from typed: String) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return address(from: text) ?? (text.isEmpty || hasScheme(text) ? nil : search(text))
    }

    /// The page an agent named, never a search: one that got an address wrong
    /// would send it (a path, a name) to a search engine, with nobody asked.
    /// On a website "/about" is that site's, but a path in `root`, the folder
    /// it works in, is that file, not something to ask the site for.
    static func url(fromAgent said: String, on page: URL? = nil, root: URL) -> URL? {
        let text = said.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = text.first, "/?#.".contains(first) else { return address(from: text) }
        let folder = root.path(percentEncoded: false)
        let isOurs = text.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
        guard let page, page.host() != nil || page.isFileURL, !isOurs else { return address(from: text) }
        return URL(string: text, relativeTo: page)?.absoluteURL
    }

    /// An address, a bare port or a file's whole path; nil for anything else.
    private static func address(from typed: String) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let port = Int(text), (1...65535).contains(port), text.allSatisfy(\.isNumber) {
            return URL(string: "http://localhost:\(port)")
        }
        if hasScheme(text) { return URL(string: text) }
        if text.hasPrefix("/") || text.hasPrefix("~/") { return URL(filePath: (text as NSString).expandingTildeInPath) }
        guard looksLikeAddress(text) else { return nil }
        let scheme = isPrivate(host: hostPart(of: text)) ? "http" : "https"
        guard let url = URL(string: "\(scheme)://\(text)"), url.host() != nil else { return nil }
        return url
    }

    /// "example.com", "localhost:5173/recipes", or a file's name.
    static func display(_ url: URL) -> String {
        if url.isFileURL { return url.lastPathComponent }
        guard let host = url.host(), !host.isEmpty else { return url.absoluteString }
        var shown = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        if let port = url.port { shown += ":\(port)" }
        if isLoopback(host: host), url.path().count > 1 { shown += url.path() }
        return shown
    }

    /// Just where it is: "example.com", "localhost:5173", "file".
    static func site(_ url: URL) -> String {
        if url.isFileURL { return "file" }
        guard let host = url.host(), !host.isEmpty else { return "" }
        return (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host) + (url.port.map { ":\($0)" } ?? "")
    }

    /// This Mac by name or number.
    static func isLoopback(host: String) -> Bool {
        let host = bare(host)
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "0.0.0.0" || host.hasPrefix("127.")
    }

    /// This Mac or something on its networks, not the public web: what a
    /// sandbox can't reach by itself. Anything written as a number counts
    /// unless it's plainly a public IPv4 address (127.1 and 2130706433 are
    /// this Mac too).
    static func isPrivate(host: String) -> Bool {
        let host = bare(host)
        if host.isEmpty || host.contains(":") || isLoopback(host: host) { return true }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count < 2 { return true }
        if [".local", ".internal", ".lan", ".home.arpa", ".ts.net"].contains(where: host.hasSuffix) { return true }
        guard let last = labels.last, last.first?.isNumber == true else { return false }
        let octets = labels.compactMap { $0.allSatisfy(\.isNumber) && ($0 == "0" || !$0.hasPrefix("0")) ? UInt8($0) : nil }
        guard octets.count == 4, labels.count == 4 else { return true }
        return isPrivate(ipv4: octets)
    }

    static func isPrivate(ipv4 o: [UInt8]) -> Bool {
        switch (o[0], o[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168), (224..., _): true
        case (172, 16...31), (100, 64...127): true
        default: false
        }
    }

    static func isPrivate(ipv6 b: [UInt8]) -> Bool {
        // ::, ::1, and IPv4 written as IPv6 (::ffff:a.b.c.d, 64:ff9b::a.b.c.d).
        if b[0..<10].allSatisfy({ $0 == 0 }) { return b[10] == 0xff ? isPrivate(ipv4: Array(b[12...])) : true }
        if b[0] == 0, b[1] == 0x64, b[2] == 0xff, b[3] == 0x9b { return isPrivate(ipv4: Array(b[12...])) }
        return b[0] & 0xfe == 0xfc || (b[0] == 0xfe && b[1] & 0xc0 == 0x80) || b[0] == 0xff
    }

    /// Whether a public-looking name leads to a private address (a name
    /// anyone can point at 127.0.0.1). One that doesn't resolve is false.
    static func resolvesToPrivate(host: String) async -> Bool {
        await Task.detached {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(bare(host), nil, &hints, &list) == 0 else { return false }
            defer { freeaddrinfo(list) }
            var next = list
            while let info = next?.pointee {
                next = info.ai_next
                guard let address = info.ai_addr else { continue }
                if info.ai_family == AF_INET {
                    let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                        withUnsafeBytes(of: p.pointee.sin_addr) { Array($0) }
                    }
                    if isPrivate(ipv4: bytes) { return true }
                } else if info.ai_family == AF_INET6 {
                    let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                        withUnsafeBytes(of: p.pointee.sin6_addr) { Array($0) }
                    }
                    if isPrivate(ipv6: bytes) { return true }
                }
            }
            return false
        }.value
    }

    private static func bare(_ host: String) -> String {
        var host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }

    private static func search(_ text: String) -> URL? {
        var parts = URLComponents(string: "https://www.google.com/search")
        parts?.queryItems = [URLQueryItem(name: "q", value: text)]
        return parts?.url
    }

    /// "https://…", "about:blank". Not "localhost:3000", where a port follows the colon.
    private static func hasScheme(_ text: String) -> Bool {
        if text.contains("://") { return !text.contains(" ") }
        return ["about:", "data:", "mailto:", "javascript:"].contains { text.lowercased().hasPrefix($0) }
    }

    private static func hostPart(of text: String) -> String {
        let host = String(text[..<(text.firstIndex { "/?#".contains($0) } ?? text.endIndex)])
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") { return String(host[...close]) }
        return host.lastIndex(of: ":").map { String(host[..<$0]) } ?? host
    }

    private static func looksLikeAddress(_ text: String) -> Bool {
        guard !text.contains(where: \.isWhitespace) else { return false }
        let host = hostPart(of: text)
        guard !host.isEmpty else { return false }
        if host.lowercased() == "localhost" || host.hasPrefix("[") { return true }
        // "myserver:3000" is an address; "myserver" is a search.
        if !host.contains(".") { return text.count > host.count }
        return !host.hasSuffix(".") && !host.hasPrefix(".")
    }
}
