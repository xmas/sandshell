import AppKit
import Observation
import SwiftUI
import Synchronization
import Testing
@testable import Sandshell

// `InspectorSelection`: the pane Sandshell Settings shows, which the window
// switches without rebuilding its view.

@MainActor
struct InspectorSelectionTests {
    @Test(arguments: InspectorPane.allCases)
    func startsOnThePaneAskedFor(pane: InspectorPane) {
        #expect(InspectorSelection(pane).pane == pane)
    }

    @Test func selectSwitchesPanes() {
        let selection = InspectorSelection(.general)
        selection.select(.accounts)
        #expect(selection.pane == .accounts)
        selection.select(.remote)
        #expect(selection.pane == .remote)
    }

    /// Showing the window again on the pane it shows doesn't redraw it.
    @Test(.tags(.edgeCase))
    func selectingTheShownPaneDoesNotNotify() {
        let selection = InspectorSelection(.editor)
        let flag = ChangeFlag()
        withObservationTracking { _ = selection.pane } onChange: { flag.changed.withLock { $0 = true } }
        selection.select(.editor)
        #expect(flag.changed.withLock { $0 } == false)
        selection.select(.sandboxes)
        #expect(flag.changed.withLock { $0 })
    }
}

/// Set when an observed property changes (`onChange` is `@Sendable`).
private final class ChangeFlag: Sendable {
    let changed = Mutex(false)
}

struct InspectorPaneTests {
    /// The window's title is the pane's (the HIG), so each reads as one.
    @Test func titlesAreCapitalized() {
        #expect(InspectorPane.general.title == "General")
        #expect(InspectorPane.sandboxes.title == "Sandboxes")
        #expect(InspectorPane.network.title == "Network")
        #expect(InspectorPane.remote.title == "Remote")
    }

    /// Settings holds only the app's own: a folder's panes are Folder Settings'.
    @Test func noFolderPanes() {
        let names = Set(InspectorPane.allCases.map(\.rawValue))
        #expect(names.isDisjoint(with: FolderSettingsPane.allCases.map(\.rawValue).filter { $0 != "accounts" && $0 != "general" }))
    }
}

struct FolderSettingsPaneTests {
    @Test(arguments: FolderSettingsPane.allCases)
    func aPaneRoundTripsThroughItsName(pane: FolderSettingsPane) {
        #expect(FolderSettingsPane(rawValue: pane.rawValue) == pane)
    }
}

/// The tray's width is the person's: picking a pane doesn't move its edge.
@MainActor
struct FolderSettingsTrayWidthTests {
    @Test func everyPaneKeepsTheWidth() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "tray-width-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "tray-width-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let controller = WorkspaceController(workspace: Workspace(rootURL: root, containerName: "tray-width"),
                                             store: try WorkspaceStore.shared(root: root))
        let tray = FolderSettingsTrayController(workspace: controller, defaults: defaults)
        let desk = NSViewController()
        desk.view = NSView()
        let split = NSSplitViewController()
        split.addSplitViewItem(NSSplitViewItem(viewController: desk))
        // As the window has it.
        let item = NSSplitViewItem(viewController: tray)
        item.holdingPriority = .init(270)
        item.minimumThickness = FolderSettingsTrayController.minimumWidth
        item.maximumThickness = 620
        split.addSplitViewItem(item)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 780), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1240, height: 780))
        for width in [FolderSettingsTrayController.minimumWidth, FolderSettingsTrayController.width] {
            tray.attach(on: .general)
            split.splitView.setPosition(1240 - width - split.splitView.dividerThickness, ofDividerAt: 0)
            window.layoutIfNeeded()
            let set = tray.view.frame.width
            #expect(abs(set - width) < 2)
            for pane in FolderSettingsPane.allCases + [.general] {
                tray.model.pane = pane
                RunLoop.main.run(until: .now + 0.05)
                window.layoutIfNeeded()
                #expect(tray.view.frame.width == set, "\(pane.title)")
            }
        }
        // Nothing runs past its edges at its narrowest.
        let room = FolderSettingsTrayController.minimumWidth - DeskView.gap
        for pane in FolderSettingsPane.allCases {
            tray.model.pane = pane
            let content = NSHostingController(rootView: FolderSettingsView(controller: controller, model: tray.model) {})
            #expect(content.sizeThatFits(in: NSSize(width: room, height: 700)).width <= room + 0.01, "\(pane.title)")   // (equal shares of it round)
        }
        tray.model.pane = .general
        #expect(FolderSettingsPane.last(in: defaults) == .general)
    }

    /// The header is as far from the tray's top as from its side: the window's
    /// hidden title bar, over the tray's top, takes no room in it.
    @Test func headerIsAsCloseToTheTopAsToTheSide() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "tray-header-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "tray-header-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let controller = WorkspaceController(workspace: Workspace(rootURL: root, containerName: "tray-header"),
                                             store: try WorkspaceStore.shared(root: root))
        controller.updateRootProfile { $0.colorHex = "#FF00FF" }   // (nothing else in the tray is)
        let tray = FolderSettingsTrayController(workspace: controller, defaults: defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 780),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentViewController = tray
        window.setContentSize(NSSize(width: 460, height: 780))
        tray.attach(on: .general)
        window.layoutIfNeeded()
        RunLoop.main.run(until: .now + 0.1)

        let view = tray.view
        let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        let scale = CGFloat(picture.pixelsWide) / view.bounds.width
        func isBadge(_ x: Int, _ y: Int) -> Bool {
            guard let c = picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
            return c.redComponent > 0.8 && c.greenComponent < 0.4 && c.blueComponent > 0.8
        }
        // The badge's top edge at its middle, and its leading edge at its middle.
        let middle = Int((16 + 15) * scale)
        let top = try #require((0..<Int(120 * scale)).first { isBadge(middle, $0) })
        let side = try #require((0..<Int(60 * scale)).first { isBadge($0, top + Int(4 * scale) + Int(4 * scale)) })
        #expect(abs(CGFloat(top) / scale - DeskView.gap - 16) <= 1)
        #expect(abs(CGFloat(side) / scale - 16) <= 1)
    }
}
