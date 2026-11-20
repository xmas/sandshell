import SwiftUI

/// The setup sheet's folder: its mark as it'll look, its name and path, and
/// Choose…; a folder dropped on it is the folder.
struct SetupFolderCard: View {
    let profile: RootProfile
    /// Opened before: Open opens it as it is.
    let isKnown: Bool
    let onChoose: () -> Void
    let onDrop: (URL) -> Void

    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Folder").font(.role(.meta)).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                RootIconMark(profile: profile, side: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.name).font(.role(.bodyEmphasis)).lineLimit(1)
                    Text(profile.path.tildeAbbreviated).font(.role(.code)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("Choose…", action: onChoose)
            }
            .padding(12)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.accentColor.opacity(targeted ? 0.14 : 0.05))
                    .strokeBorder(Color.accentColor.opacity(targeted ? 0.8 : 0.35), style: StrokeStyle(lineWidth: 1.2, dash: [5, 3]))
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard let folder = urls.first(where: { OpenPalette.subfolders($0.path(percentEncoded: false)) != nil }) else { return false }
                onDrop(folder)
                return true
            } isTargeted: { targeted = $0 }
            .accessibilityIdentifier("setup-folder")
            if isKnown {
                Text("This folder is already a Sandshell workspace: Open opens it with its saved settings.")
                    .font(.role(.meta)).foregroundStyle(.secondary)
            }
        }
    }
}
