import AppKit
import SwiftUI

/// Sandshell Settings (⌘,): one window for the app, whichever folder is in
/// front — the HIG's Settings item is for app-level settings only; a folder's
/// are its Folder Settings (File ▸ Folder Settings…, ⇧⌘,). Titled with the
/// pane shown, it opens on the pane used last; it can't be minimized or zoomed.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: SettingsWindowController?
    private static let lastPaneKey = "settingsLastPane"

    /// The pane shown; the view is built once, so showing the window again
    /// keeps a pane's unapplied edits (and any confirmation it has up).
    private let selection: InspectorSelection
    /// The folder whose window lists this Mac's sandboxes (Settings ▸ Sandboxes).
    private weak var sandboxes: WorkspaceController?

    /// Show Settings: on `pane` when one is asked for, else as it is (a new
    /// window on the pane used last). `folder` is the front folder, if any.
    static func show(pane: InspectorPane? = nil, folder: WorkspaceController?) {
        let settings = shared ?? SettingsWindowController(pane: pane ?? lastPane)
        shared = settings
        if let pane { settings.selection.select(pane) }
        if let folder, settings.sandboxes !== folder {
            settings.sandboxes = folder
            settings.rebuild()
        }
        settings.showWindow(nil)
        settings.window?.makeKeyAndOrderFront(nil)
    }

    /// The Settings window while it's open (the same for every folder's window).
    static func window(for owner: NSWindow) -> NSWindow? {
        guard let window = shared?.window, window.isVisible else { return nil }
        return window
    }

    /// A folder's window is closing: Settings stops listing sandboxes through it.
    static func close(for owner: NSWindow) {
        guard let settings = shared, let folder = settings.sandboxes,
              (owner.windowController as? MainWindowController)?.workspaceController === folder else { return }
        settings.sandboxes = nil
        settings.rebuild()
    }

    /// A wider pane (Network) grows to the right: keep it on the screen.
    func windowDidResize(_ notification: Notification) {
        guard let window, let screen = window.screen?.visibleFrame, window.frame.maxX > screen.maxX else { return }
        window.setFrameOrigin(NSPoint(x: max(screen.minX, screen.maxX - window.frame.width), y: window.frame.minY))
    }

    static var lastPane: InspectorPane {
        UserDefaults.standard.string(forKey: lastPaneKey).flatMap(InspectorPane.init(rawValue:)) ?? .general
    }

    private init(pane: InspectorPane) {
        self.selection = InspectorSelection(pane)
        // Not miniaturizable or resizable: its minimize and zoom buttons are dimmed.
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("SettingsWindow")
        super.init(window: window)
        window.delegate = self
        rebuild()
        if !window.setFrameUsingName("SettingsWindow") { window.center() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func rebuild() {
        let key = Self.lastPaneKey
        let view = InspectorView(selection: selection, sandboxes: sandboxes,
                                 onClose: { [weak self] in self?.close() },
                                 onPaneChange: { [weak self] p in
                                     UserDefaults.standard.set(p.rawValue, forKey: key)
                                     self?.window?.title = p.title
                                 })
        window?.contentViewController = NSHostingController(rootView: view)
        window?.title = selection.pane.title
        UserDefaults.standard.set(selection.pane.rawValue, forKey: key)
    }
}
