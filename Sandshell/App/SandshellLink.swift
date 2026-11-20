import Foundation

/// A `sandshell://` link — from the `sandshell` CLI, Shortcuts, Finder, or a
/// web page (anyone can send one: what it would change is confirmed, and a
/// prompt is only ever typed in, never sent).
enum SandshellLink: Equatable {
    /// `open?workspace=<path>&ro=<path>…&rw=<path>…[&runs=mac|sandbox][&chat=1][&prompt=…]`:
    /// a folder, extra mounts, how its agents run, and a chat started in it
    /// (with its prompt typed in).
    case open(path: String, ro: [URL], rw: [URL], runs: AgentRunner?, chat: Bool, prompt: String?)
    /// `chat[?prompt=…]`: a chat on this Mac (the Welcome's Start Chatting).
    case chat(prompt: String?)
    /// Anything else.
    case unknown

    init(_ url: URL) {
        guard url.scheme == "sandshell" else { self = .unknown; return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.last { $0.name == name }?.value }
        let prompt = value("prompt").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        switch url.host {
        case "open":
            guard let path = value("workspace"), !path.isEmpty else { self = .unknown; return }
            func folders(_ name: String) -> [URL] {
                items.filter { $0.name == name }.compactMap(\.value).map { URL(filePath: $0, directoryHint: .checkFileSystem) }
            }
            let chat = value("chat").map { ["1", "true", "yes"].contains($0.lowercased()) } ?? false
            self = .open(path: path, ro: folders("ro"), rw: folders("rw"), runs: value("runs").flatMap(AgentRunner.init(rawValue:)),
                         chat: chat, prompt: prompt)
        case "chat":
            self = .chat(prompt: prompt)
        default:
            self = .unknown
        }
    }
}
