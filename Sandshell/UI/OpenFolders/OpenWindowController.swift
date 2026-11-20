import SwiftUI

/// The Open palette's window: floating over whatever's in front, Spotlight-
/// style (no title bar; it moves by its background), gone on Esc, on opening
/// something, or when another window takes the keyboard.
final class OpenWindowController: NSWindowController, NSWindowDelegate {
    init(initialQuery: String = "", onOpen: @escaping (URL, OpenPalette.Intent) -> Void, onChoose: @escaping () -> Void) {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 460),
                             styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
        window.title = "Open"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isMovableByWindowBackground = true
        window.isRestorable = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = false
        window.isFloatingPanel = true
        window.level = .floating
        window.minSize = NSSize(width: 460, height: 300)
        super.init(window: window)
        window.delegate = self

        let view = OpenFoldersView(
            onOpen: { [weak self] url, intent in
                self?.close()
                onOpen(url, intent)
            },
            onChoose: { [weak self] in
                // The Open panel takes the keyboard: close first, then choose.
                self?.close()
                onChoose()
            },
            onClose: { [weak self] in self?.close() },
            initialQuery: initialQuery)
        // Setting the content view controller resizes the window to the SwiftUI
        // view's fitting size (which for a ScrollView is tiny). Don't let SwiftUI
        // drive the window size; set ours afterwards, then let a remembered
        // user resize win over it.
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(NSSize(width: 620, height: 460))
        Self.placeHigh(window)
        window.setFrameAutosaveName("OpenPalette")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Centered across, a third of the way down the screen (as Spotlight sits).
    private static func placeHigh(_ window: NSWindow) {
        guard let screen = NSScreen.main?.visibleFrame else { return window.center() }
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: (screen.midX - size.width / 2).rounded(),
                                      y: (screen.maxY - screen.height / 3 - size.height / 2).rounded()))
    }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Clicked away from: it goes, as Spotlight does.
    func windowDidResignKey(_ notification: Notification) {
        guard !AutomatedRun.isActive else { return }
        close()
    }
}
