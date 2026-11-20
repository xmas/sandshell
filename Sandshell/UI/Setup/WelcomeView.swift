import SwiftUI

/// The first-launch Welcome (and File ▸ Welcome to Sandshell…): one question,
/// not a wizard — chat right away on this Mac, or set sandboxes up. Starting
/// to chat needs nothing installed; sandboxes need Docker sbx, and the card
/// says whether this Mac has it.
struct WelcomeView: View {
    let hasSbx: Bool
    let onStartChatting: () -> Void
    let onSetUpSandboxes: () -> Void
    let onInstallSbx: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let appIcon = NSApp.applicationIconImage {
                Image(nsImage: appIcon).resizable().frame(width: 64, height: 64).accessibilityHidden(true)
            }
            Text("Welcome to Sandshell").font(.role(.title)).padding(.top, 10)
            Text("Chat with Claude about anything on your Mac, or let agents work inside a sandbox.")
                .font(.role(.body)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding(.top, 4)
            HStack(alignment: .top, spacing: 14) {
                WelcomeCard(title: "Start chatting", symbol: "laptopcomputer", tint: .orange, prominent: true,
                            points: [("checkmark", "No setup: uses your Claude sign-in"),
                                     ("checkmark", "In ~/Sandshell, or any folder"),
                                     ("eye", "Sees what you can; asks before changes")],
                            button: "Start Chatting", id: "welcome-start-chatting", action: onStartChatting)
                WelcomeCard(title: "Set up sandboxes", symbol: "cube", tint: .teal, prominent: false,
                            points: [("shield", "Agents work in their own VM"),
                                     ("bolt", "No approvals needed, nothing outside its mounts"),
                                     hasSbx ? ("checkmark", "Docker sbx is installed")
                                            : ("exclamationmark.triangle", "Needs Docker sbx: not found")],
                            button: hasSbx ? "Choose a Folder…" : "Install sbx…",
                            id: "welcome-set-up-sandboxes", action: hasSbx ? onSetUpSandboxes : onInstallSbx)
            }
            .padding(.top, 24)
            Text("You can give any folder a sandbox later: from its window, or with ⌥↩ in Open (⌘O).")
                .font(.role(.meta)).foregroundStyle(.secondary)
                .padding(.top, 18)
        }
        .padding(.horizontal, 32).padding(.top, 28).padding(.bottom, 24)
        .frame(width: 620)
    }
}

/// One of the Welcome's two choices: what it is, three things about it, and its button.
struct WelcomeCard: View {
    let title: String
    let symbol: String
    let tint: Color
    /// The first choice: its button is the default one.
    let prominent: Bool
    let points: [(symbol: String, text: String)]
    let button: String
    let id: String
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.role(.title)).foregroundStyle(tint)
                Text(title).font(.role(.bodyEmphasis))
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                    Label(point.text, systemImage: point.symbol)
                        .font(.role(.meta)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Group {
                if prominent {
                    Button(button, action: action).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(tint)
                } else {
                    Button(button, action: action)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityIdentifier(id)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: 14)
                .fill(prominent ? tint.opacity(0.07) : Color.clear)
                .strokeBorder(prominent ? tint.opacity(0.55) : Color(nsColor: .separatorColor))
        }
    }
}

/// Hosts the Welcome in its own window.
@MainActor
final class WelcomeWindowController: NSWindowController {
    /// Docker's sbx install guide (the Welcome's Install sbx…).
    static let installGuide = URL(string: "https://docs.docker.com/ai/sandboxes/")!

    init(onStartChatting: @escaping () -> Void, onSetUpSandboxes: @escaping () -> Void) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 440),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Welcome to Sandshell"
        window.isMovableByWindowBackground = true
        window.isRestorable = false
        super.init(window: window)
        let view = WelcomeView(
            hasSbx: OpenPalette.defaultRunner() == .sandbox,
            onStartChatting: { [weak self] in self?.close(); onStartChatting() },
            onSetUpSandboxes: { [weak self] in self?.close(); onSetUpSandboxes() },
            onInstallSbx: { NSWorkspace.shared.open(Self.installGuide) })
        window.contentViewController = NSHostingController(rootView: view)
        window.center()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
