import AppKit
import Testing
@testable import Sandshell

/// A board in a window of its own (`AppWindowController`): one per board,
/// titled by it, gone from the list once closed. Not made full screen here.
@MainActor
struct BoardWindowControllerTests {
    private func board(title: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sandshell-board-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"title": "\#(title)", "artboards": [{"file": "a.html"}]}"#.utf8)
            .write(to: folder.appending(path: CanvasBoard.fileName))
        try Data("<h1>Hi</h1>".utf8).write(to: folder.appending(path: "a.html"))
        return folder
    }

    @Test func oneWindowPerBoardTitledByIt() throws {
        let folder = try board(title: "Onboarding")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = AppWindowController.show(CanvasApp(folder), fullScreen: false)
        defer { first.close() }
        #expect(first.window?.title == "Onboarding")
        #expect((first.app as? CanvasApp)?.canvas.board?.artboards.map(\.id) == ["a.html"])
        let again = AppWindowController.show(CanvasApp(folder), fullScreen: false)
        #expect(again === first, "Opening it again brings that window forward")
        #expect(first.window?.collectionBehavior.contains(.fullScreenPrimary) == true)
    }

    @Test func closingForgetsIt() throws {
        let folder = try board(title: "Settings")
        defer { try? FileManager.default.removeItem(at: folder) }
        let shown = AppWindowController.show(CanvasApp(folder), fullScreen: false)
        shown.close()
        #expect(!AppWindowController.windows.contains { $0 === shown })
        let fresh = AppWindowController.show(CanvasApp(folder), fullScreen: false)
        defer { fresh.close() }
        #expect(fresh !== shown)
    }

    /// Its pane has the page back when the window closes, or the browser does.
    @Test func aBrowserIsInItsWindowOrItsPane() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "sandshell-browser-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = WorkspaceController(workspace: Workspace(rootURL: root, containerName: "browser-window"),
                                             store: try WorkspaceStore.shared(root: root))
        defer { controller.windowClosed() }
        let browser = UUID(), hub = BrowserHub.hub(for: root)
        let app = try #require(DeskApp.make(CanvasRef(browser: browser), of: UUID(), in: controller))
        #expect(app.kind == "Browser" && !app.isInWindow)
        let shown = AppWindowController.show(app.another(), fullScreen: false)
        #expect(shown.app.isInWindow && shown.app !== app && hub.inWindow == [browser])
        #expect(AppWindowController.show(app.another(), fullScreen: false) === shown)
        shown.close()
        #expect(hub.inWindow.isEmpty && AppWindowController.window(of: browser) == nil)
        AppWindowController.show(app.another(), fullScreen: false)
        hub.close(browser)
        #expect(hub.inWindow.isEmpty && AppWindowController.window(of: browser) == nil, "a closed browser has no window")
    }
}
