import Observation

/// The Settings window's selected pane, kept by its window controller so the
/// window can switch panes without rebuilding the view (and the panes' edits).
@MainActor
@Observable
final class InspectorSelection {
    private(set) var pane: InspectorPane

    init(_ pane: InspectorPane) { self.pane = pane }

    func select(_ pane: InspectorPane) {
        if pane != self.pane { self.pane = pane }
    }
}
