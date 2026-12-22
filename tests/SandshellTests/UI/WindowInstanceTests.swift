import AppKit
import Foundation
import Testing
@testable import Sandshell

// Tests for what keeps several windows on one folder apart: the instance index
// a new window takes (`MainWindowController.freeInstanceIndex`, and
// `instanceIndex(requested:used:)` for one restored at launch, which picks its
// frame, split and Files autosave names) and the key its pane layout is saved
// under (`PaneTreeController.layoutKey`). Paths are under `/srv`, which doesn't
// exist, so nothing on disk is consulted.

struct WindowInstanceIndexTests {
    @Test("A new window takes the lowest index no open window on its folder holds", arguments: [
        ([], 0),
        ([0], 1),
        ([0, 1], 2),
        ([1], 0),
        ([0, 2], 1),
        ([1, 2], 0),
        ([2, 0, 1], 3),
    ] as [([Int], Int)])
    func freeIndex(used: [Int], expected: Int) {
        #expect(MainWindowController.freeInstanceIndex(used: used) == expected)
    }

    @Test("A restored window keeps the index it had unless an open window holds it", arguments: [
        (nil, [], 0),
        (nil, [0, 2], 1),
        (2, [0], 2),
        (0, [], 0),
        (1, [0, 1], 2),
        (-1, [], 0),
    ] as [(Int?, [Int], Int)])
    func requestedIndex(requested: Int?, used: [Int], expected: Int) {
        #expect(MainWindowController.instanceIndex(requested: requested, used: used) == expected)
    }

    @Test func duplicatingAfterTheFirstWindowClosedKeepsOpenWindowsApart() {
        var open: [Int] = []
        open.append(MainWindowController.freeInstanceIndex(used: open))   // the folder's window
        open.append(MainWindowController.freeInstanceIndex(used: open))   // Duplicate Window
        open.removeFirst()                                                // close the first
        open.append(MainWindowController.freeInstanceIndex(used: open))   // Duplicate again
        #expect(Set(open).count == open.count, "open windows' indexes \(open) collide")
    }
}

struct PaneLayoutKeyTests {
    private let root = URL(fileURLWithPath: "/srv/project")

    @Test func theFirstWindowKeepsTheFolderKey() {
        #expect(PaneTreeController.layoutKey(root: root, instanceIndex: 0) == "paneLayout:/srv/project")
    }

    @Test func eachWindowOnAFolderSavesUnderItsOwnKey() {
        let keys = (0..<4).map { PaneTreeController.layoutKey(root: root, instanceIndex: $0) }
        #expect(Set(keys).count == keys.count)
        #expect(keys[2] == "paneLayout:/srv/project#2")
    }

    @Test func theKeyNamesTheStandardizedFolder() {
        let unstandardized = URL(fileURLWithPath: "/srv/other/../project")
        #expect(PaneTreeController.layoutKey(root: unstandardized, instanceIndex: 1) == "paneLayout:/srv/project#1")
    }
}

/// Black rounded corners, only in full screen (`ScreenCorners`). The window
/// isn't really taken there: it's told it was, as AppKit does.
@MainActor
struct ScreenCornersTests {
    private let window: NSWindow = {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }()

    private func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: window) }

    /// Whether a point of the content is under black.
    private func isBlack(_ corners: ScreenCorners, _ x: CGFloat, _ y: CGFloat) -> Bool {
        corners.layers.contains { layer in
            layer.frame.contains(CGPoint(x: x, y: y))
                && layer.path?.contains(CGPoint(x: x - layer.frame.minX, y: y - layer.frame.minY), using: .evenOdd) == true
        }
    }

    @Test func theyComeAndGoWithFullScreenAndFollowItsSize() throws {
        let corners = ScreenCorners(window, isOn: { true })
        #expect(corners.layers.isEmpty, "a window has its own corners")
        post(NSWindow.didEnterFullScreenNotification)
        for size in [NSSize(width: 400, height: 300), NSSize(width: 640, height: 500)] {
            window.setContentSize(size)
            post(NSWindow.didResizeNotification)
            let (w, h) = (try #require(window.contentView).bounds.width, try #require(window.contentView).bounds.height)
            for (x, y) in [(1, 1), (w - 1, 1), (1, h - 1), (w - 1, h - 1)] { #expect(isBlack(corners, x, y), "\(x), \(y)") }
            let r = ScreenCorners.radius + 1   // past the corner's own edge
            for (x, y) in [(r, r), (w - r, r), (r, h - r), (w - r, h - r), (r / 2, r / 2), (w / 2, 1), (w / 2, h / 2)] {
                #expect(!isBlack(corners, x, y), "\(x), \(y)")
            }
        }
        #expect(window.contentView?.layer?.sublayers?.filter { $0 is CAShapeLayer }.count == 4)
        post(NSWindow.willExitFullScreenNotification)
        #expect(corners.layers.isEmpty && window.contentView?.layer?.sublayers?.contains { $0 is CAShapeLayer } != true)
    }

    @Test func turnedOffOrOnWhileInFullScreen() {
        var isOn = false
        let corners = ScreenCorners(window, isOn: { isOn })
        post(NSWindow.didEnterFullScreenNotification)
        #expect(corners.layers.isEmpty)
        isOn = true
        NotificationCenter.default.post(name: ScreenCorners.didChange, object: nil)
        #expect(corners.layers.count == 4)
        isOn = false
        NotificationCenter.default.post(name: ScreenCorners.didChange, object: nil)
        #expect(corners.layers.isEmpty)
    }
}
