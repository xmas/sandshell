import AppKit
import Observation
import SwiftUI

/// The first-launch Welcome (and File ▸ Welcome to Sandshell…): one question,
/// not a wizard — chat right away on this Mac, or set sandboxes up. Starting
/// to chat needs nothing installed; sandboxes need Docker's sbx, which its card
/// installs and signs in to (`SbxSetupModel`).
struct WelcomeView: View {
    let sbx: SbxSetupModel
    let onStartChatting: () -> Void
    /// False if no folder was picked: the Welcome stays.
    let onChatInFolder: () -> Bool
    let onSetUpSandboxes: () -> Void
    let onSbxGuide: () -> Void
    let onDismiss: () -> Void
    /// On unless you've turned it off; saved when you go on, touched or not.
    /// Dismissing saves only a change: it costs, so it isn't turned on by closing a window.
    @State private var showsWorkingOn = WorkingOn.chosen ?? true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Drawn into the picture, not type: the one big line in the app.
            Text("Claude on\nyour Mac, or\nin a sandbox.").font(.mark(38, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text("A sandbox is its own VM. Claude reaches only the folders and sites you let it.")
                .font(.role(.reading)).opacity(0.85)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 290, alignment: .leading).padding(.top, 12)
            HStack(spacing: 10) {
                Button("Start a Chat") { goOn(onStartChatting) }
                    .buttonStyle(OceanButtonStyle(isMain: true)).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("welcome-start-chatting")
                Button("In a Folder…", action: chatInFolder)
                    .buttonStyle(OceanButtonStyle()).accessibilityIdentifier("welcome-chat-in-folder")
                Button(sbx.button) { if sbx.isReady { goOn(onSetUpSandboxes) } else { sbx.run() } }
                    .buttonStyle(OceanButtonStyle()).accessibilityIdentifier("welcome-set-up-sandboxes")
                if sbx.isRunning { ProgressView().controlSize(.small) }
            }
            .padding(.top, 24)
            HStack(spacing: 6) {
                Text(sbx.note).opacity(0.85)
                if !sbx.isReady, !sbx.isRunning {
                    Button("What’s sbx?", action: onSbxGuide).buttonStyle(.plain).underline()
                        .accessibilityIdentifier("welcome-about-sbx")
                }
            }
            .font(.role(.meta)).padding(.top, 10)
            Spacer(minLength: 20)
            HStack(alignment: .bottom, spacing: 14) {
                WorkingOnToggle(isOn: $showsWorkingOn).font(.role(.body)).toggleStyle(.switch).tint(.green)
                Spacer(minLength: 0)
                Button("Dismiss", action: onDismiss).buttonStyle(OceanButtonStyle()).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("welcome-dismiss")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 44).padding(.top, 40).padding(.bottom, 28)
        .frame(width: 680, height: 460, alignment: .topLeading)
        .background(alignment: .topTrailing) {
            Image(.welcomeWhale).resizable().frame(width: 360, height: 360)
                .offset(x: 20, y: -54).accessibilityHidden(true)   // its fins clear of the buttons
        }
        .background { Ocean().ignoresSafeArea() }
        .environment(\.colorScheme, .dark)
    }

    private func goOn(_ action: () -> Void) {
        WorkingOn.isOn = showsWorkingOn
        action()
    }

    private func chatInFolder() {
        if onChatInFolder() { WorkingOn.isOn = showsWorkingOn }
    }
}

/// Where Docker's sbx, which sandboxes run on, stands on this Mac.
enum SbxSetup: Equatable {
    case missing(hasHomebrew: Bool)
    case signedOut
    /// `isSignedIn` nil: sbx didn't say.
    case installed(isSignedIn: Bool?)

    init(hasSbx: Bool, hasHomebrew: Bool, isSignedIn: Bool?) {
        self = !hasSbx ? .missing(hasHomebrew: hasHomebrew) : isSignedIn == false ? .signedOut : .installed(isSignedIn: isSignedIn)
    }

    /// Whether you're signed in to Docker, from `sbx diagnose --json`: its
    /// sign-in check, found by `id` (names change between releases). Nil when it
    /// has none or its answer isn't plain: Docker doesn't document the ids or
    /// the statuses, so a guess mustn't send someone to sign in again.
    static func isSignedIn(diagnosis: String) -> Bool? {
        guard let start = diagnosis.firstIndex(of: "{"),
              let json = try? JSONSerialization.jsonObject(with: Data(diagnosis[start...].utf8)) as? [String: Any],
              let checks = json["checks"] as? [[String: Any]] else { return nil }
        let found = checks.filter { check in
            let words = (check["id"] as? String ?? "").lowercased().split { !$0.isLetter }
            return !words.contains("ssh") && words.contains { ["auth", "authentication", "authenticated", "login"].contains($0) }
        }
        guard found.count == 1, let check = found.first else { return nil }
        switch (check["status"] as? String)?.lowercased() {
        case "pass", "passed", "ok": return true
        case "fail", "failed", "error": return false
        default: return nil
        }
    }

    /// What the setup window runs: sbx if it's `missing` (`sbx` nil), with
    /// Homebrew first if there's none, then Docker's sign-in, then sbx's
    /// recommended network rules, unless some are set. `done` gets "done" or "failed".
    /// sbx's output goes to a file, never `$(…)`: the daemon it may start would
    /// hold that open for good.
    static func script(sbx: String?, done: URL) -> String {
        """
        #!/bin/bash
        DONE=\(SbxCommand.shellQuote(done.path(percentEncoded: false)))
        SBX=\(SbxCommand.shellQuote(sbx ?? ""))
        PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
        step() { printf '\\n\\033[1m%s\\033[0m\\n' "$1"; }
        stop() {
          printf '\\n%s\\nTo try again, use the button in the Welcome window.\\n\\n' "$1"
          printf failed > "$DONE"
          exec "${SHELL:-/bin/zsh}" -l
        }

        if [ -z "$SBX" ]; then
          if ! command -v brew >/dev/null; then
            step "Installing Homebrew"
            echo "Docker's sbx is installed with it. It says what it will do, and asks for your Mac password."
            INSTALLER="$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" || stop "Couldn't download Homebrew."
            /bin/bash -c "$INSTALLER" || stop "Homebrew wasn't installed."
            hash -r
          fi
          step "Installing sbx"
          echo "brew install --cask docker/tap/sbx"
          brew install --cask docker/tap/sbx || stop "sbx wasn't installed."
          hash -r
          SBX="$(command -v sbx)" || stop "sbx was installed, but isn't where it should be."
        fi

        step "Signing in to Docker"
        echo "Your browser opens. A Docker account is free."
        "$SBX" login || stop "You're not signed in to Docker yet."

        step "Network rules"
        SAID="$(mktemp)"
        if "$SBX" policy init balanced > "$SAID" 2>&1 < /dev/null; then
          echo "Set to Balanced, which sbx recommends: common developer sites are allowed, others ask you first."
        else
          echo "Left as they were. sbx said:"
          cat "$SAID"
        fi
        rm -f "$SAID"

        printf done > "$DONE"
        step "All set. Go on in the Welcome window."
        read -r -p "Press Return to close this one. "
        """
    }
}

/// The Welcome's sbx: what's there, and the window that sets it up, where you
/// see each command and can answer it. Nothing runs until you press the button.
@MainActor @Observable
final class SbxSetupModel {
    /// One for the app: closing the Welcome and opening it again mid-install
    /// finds the same install.
    static let shared = SbxSetupModel()

    private(set) var state: SbxSetup
    private(set) var isRunning = false
    /// It ended (or its window was closed): the Welcome comes forward.
    @ObservationIgnored var onFinish: () -> Void = {}
    @ObservationIgnored private var terminal: HostTerminalWindowController?
    @ObservationIgnored private var isChecking = false
    /// `sbx login` succeeded here: that's surer than what diagnose says.
    @ObservationIgnored private var hasSignedIn = false

    init(state: SbxSetup, isRunning: Bool = false) {
        self.state = state
        self.isRunning = isRunning
    }

    convenience init() {
        self.init(state: Self.look(isSignedIn: nil))
    }

    var isReady: Bool {
        if case .installed = state { !isRunning } else { false }
    }

    /// Under the buttons: what sandboxes need, or that they're ready.
    var note: String {
        if isRunning { return "Setting up sbx in its own window." }
        return switch state {
        case .missing(hasHomebrew: true): "Sandboxes need sbx, Docker’s free sandbox tool, and a Docker sign-in."
        case .missing(hasHomebrew: false): "Sandboxes need sbx, Docker’s free sandbox tool, a Docker sign-in, and Homebrew to install it."
        case .signedOut: "sbx is installed. Sign in to Docker to use sandboxes."
        case .installed(isSignedIn: true): "sbx is installed and signed in to Docker."
        case .installed: "sbx is installed."
        }
    }

    var button: String {
        if isRunning { return "Show Window" }
        return switch state {
        case .missing: "Install sbx…"
        case .signedOut: "Sign In to Docker…"
        case .installed: "Set Up a Sandbox…"
        }
    }

    private static func look(isSignedIn: Bool?) -> SbxSetup {
        SbxSetup(hasSbx: OpenPalette.defaultRunner() == .sandbox, hasHomebrew: PathFixer.which("brew") != nil, isSignedIn: isSignedIn)
    }

    /// Looks again: as the Welcome opens and each time it's in front, so sbx
    /// installed or signed in to elsewhere shows.
    func check() async {
        guard !isChecking, !isRunning else { return }
        isChecking = true
        defer { isChecking = false }
        PathFixer.addNewDirs()
        if case .missing = Self.look(isSignedIn: nil) { state = Self.look(isSignedIn: nil); return }
        var isSignedIn: Bool? = hasSignedIn ? true : nil
        if isSignedIn == nil, let diagnosis = await SbxClient.shared.diagnosis() {
            isSignedIn = SbxSetup.isSignedIn(diagnosis: diagnosis)
        }
        if !isRunning { state = Self.look(isSignedIn: isSignedIn) }
    }

    /// Installs and signs in, in a terminal window; again: shows that window.
    func run() {
        if let terminal, isRunning { return terminal.focus() }
        guard !AutomatedRun.isActive else { return }
        terminal?.close()   // one that failed, left open to read
        let done = URL.temporaryDirectory.appending(path: "sandshell-sbx-setup-\(UUID().uuidString)")
        var sbx: String?
        if case .missing = state {} else { sbx = PathFixer.sbxPath() }
        let window = HostTerminalWindowController(
            title: sbx == nil ? "Install sbx" : "Sign In to Docker", scriptBody: SbxSetup.script(sbx: sbx, done: done),
            workingDirectory: URL.homeDirectory.path(percentEncoded: false), theme: ThemeController(prefs: ThemeDefaults.prefs))
        window.onClose = { [weak self, weak window] in
            guard let self, self.terminal === window else { return }
            self.terminal = nil
            if self.isRunning { self.finish(done) }
        }
        terminal = window
        isRunning = true
        window.focus()
        Task { [weak self] in
            while let self, self.isRunning, self.terminal === window {
                if FileManager.default.fileExists(atPath: done.path(percentEncoded: false)) { return self.finish(done) }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func finish(_ done: URL) {
        let said = try? String(contentsOf: done, encoding: .utf8)
        try? FileManager.default.removeItem(at: done)
        Log.info(.app, "sbx setup: \(said ?? "closed before it ended")")
        isRunning = false
        if said == "done" { hasSignedIn = true }
        Task {
            await check()
            if said != "failed" { onFinish() }   // failed: its window says why
        }
    }
}

/// The app icon's water, behind the Welcome.
private struct Ocean: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.10, green: 0.34, blue: 0.80), Color(red: 0.02, green: 0.10, blue: 0.35)],
                       startPoint: .top, endPoint: .bottom)
    }
}

/// A button on the water: white for the main one, else a light wash of it.
private struct OceanButtonStyle: ButtonStyle {
    var isMain = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.role(.bodyEmphasis)).lineLimit(1).fixedSize()
            .foregroundStyle(isMain ? Color(red: 0.04, green: 0.18, blue: 0.50) : .white)
            .padding(.horizontal, 16).frame(height: 34)
            .background(.white.opacity(isMain ? 1 : 0.18), in: .rect(cornerRadius: 9))
            .contentShape(.rect(cornerRadius: 9))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Hosts the Welcome in its own window.
@MainActor
final class WelcomeWindowController: NSWindowController, NSWindowDelegate {
    private let sbx = SbxSetupModel.shared
    /// Docker's own page on sbx (the Welcome's What's sbx?).
    static let installGuide = URL(string: "https://docs.docker.com/ai/sandboxes/")!

    init(onStartChatting: @escaping () -> Void, onChatInFolder: @escaping () -> Bool, onSetUpSandboxes: @escaping () -> Void) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)   // the ocean's, light or dark
        window.titleVisibility = .hidden
        window.title = "Welcome to Sandshell"
        window.isMovableByWindowBackground = true
        window.isRestorable = false
        super.init(window: window)
        let view = WelcomeView(
            sbx: sbx,
            onStartChatting: { [weak self] in self?.close(); onStartChatting() },
            onChatInFolder: { [weak self] in
                guard onChatInFolder() else { return false }
                self?.close()
                return true
            },
            onSetUpSandboxes: { [weak self] in self?.close(); onSetUpSandboxes() },
            onSbxGuide: { NSWorkspace.shared.open(Self.installGuide) },
            onDismiss: { [weak self] in self?.close() })
        window.contentViewController = NSHostingController(rootView: view)
        window.center()
        window.delegate = self
        sbx.onFinish = { [weak self] in
            if self?.window?.isVisible == true { self?.present() }
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func windowDidBecomeKey(_ notification: Notification) {
        Task { await sbx.check() }
    }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
