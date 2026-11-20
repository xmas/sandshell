import SwiftUI

/// Hosts the setup sheet in its own window (first launch, and ⌘↩ on a new folder in the Open palette).
@MainActor
final class SetupWindowController: NSWindowController {
    init(welcome: Bool, folder: URL? = nil, runner: AgentRunner? = nil,
         onCreate: @escaping (URL, RootProfile, MountPolicy, [String], AgentRunner) -> Void,
         onDefault: @escaping () -> Void = {}) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 520),
            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isRestorable = false
        super.init(window: window)
        let view = SetupWizardView(
            welcome: welcome,
            defaultRoot: folder ?? WorkspaceBootstrap.defaultRoot,
            onCreate: { [weak self] url, profile, policy, kits, runner in
                onCreate(url, profile, policy, kits, runner); self?.close()
            },
            onDefault: { [weak self] in onDefault(); self?.close() },
            onCancel: { [weak self] in self?.close() },
            onOpenExisting: { [weak self] url in
                Log.info(.app, "setup: \(url.path(percentEncoded: false)) is a known workspace — opening directly")
                (NSApp.delegate as? AppDelegate)?.openWorkspace(url)
                self?.close()
            },
            runner: runner ?? OpenPalette.defaultRunner())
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
