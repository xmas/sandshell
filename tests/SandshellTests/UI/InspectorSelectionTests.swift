import Observation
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
