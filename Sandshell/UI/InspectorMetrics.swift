import SwiftUI

/// Shared size of the inspector sheet's pane area; every pane view fixes its
/// own frame to these so switching tabs never resizes the sheet.
enum InspectorMetrics {
    static let paneWidth: CGFloat = 780
    static let paneHeight: CGFloat = 720
}

extension EnvironmentValues {
    /// Whether a settings pane fixes its own frame to `InspectorMetrics` (the
    /// Settings window), or fills what it's given (the Folder Settings tray).
    @Entry var settingsPaneHasFixedSize = true
}

extension View {
    /// The settings pane's frame: `InspectorMetrics`' size in the Settings
    /// window, whatever it's given in the Folder Settings tray (or when `unless`).
    func settingsPaneFrame(unless flexible: Bool = false) -> some View {
        modifier(SettingsPaneFrame(flexible: flexible))
    }
}

private struct SettingsPaneFrame: ViewModifier {
    let flexible: Bool
    @Environment(\.settingsPaneHasFixedSize) private var fixed

    func body(content: Content) -> some View {
        if flexible {
            content
        } else if fixed {
            content.frame(width: InspectorMetrics.paneWidth, height: InspectorMetrics.paneHeight)
        } else {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
