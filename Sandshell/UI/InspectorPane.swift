import SwiftUI

/// Sandshell Settings' panes (⌘,): the app's own settings, for every folder.
/// A folder's are in its Folder Settings (`FolderSettingsPane`, ⇧⌘,).
enum InspectorPane: String, CaseIterable, Identifiable {
    case general, accounts, appearance, editor, sandboxes, network, remote
    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .accounts: "at"
        case .appearance: "paintpalette.fill"
        case .editor: "chevron.left.forwardslash.chevron.right"
        case .sandboxes: "shippingbox.fill"
        case .network: "network"
        case .remote: "antenna.radiowaves.left.and.right"
        }
    }

    /// The tab's tint.
    var color: Color {
        switch self {
        case .general: .gray
        case .accounts: .blue
        case .appearance: .purple
        case .editor: .indigo
        case .sandboxes: .brown
        case .network: .teal
        case .remote: .green
        }
    }
}
