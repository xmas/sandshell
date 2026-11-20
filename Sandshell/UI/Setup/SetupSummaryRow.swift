import SwiftUI

/// One of the setup sheet's defaults in a line — Mounts, Kits, Look — and
/// Change… (Done once it's open below).
struct SetupSummaryRow: View {
    let title: String
    let summary: String
    /// A folder mark before the summary (Look).
    var mark: RootProfile? = nil
    let isOpen: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.role(.body)).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
            if let mark { RootIconMark(profile: mark, side: 16) }
            Text(summary).font(.role(.body)).lineLimit(1).truncationMode(.tail)
            Spacer()
            Button(isOpen ? "Done" : "Change…", action: onToggle)
                .buttonStyle(.link)
                .accessibilityIdentifier("setup-change-\(title.lowercased())")
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .help(summary)
    }
}
