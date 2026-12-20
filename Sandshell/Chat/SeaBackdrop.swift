import SwiftUI

/// The empty chat: the tide line across the pane, what to do next under it,
/// the two together in the middle.
struct SeaBackdrop<Content: View>: View {
    var initialStir: Double?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 20) {
            SeaField(initialStir: initialStir)
                // It fades out before the card's edges.
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0.04), .init(color: .black, location: 0.28),
                                             .init(color: .black, location: 0.72), .init(color: .clear, location: 0.96)],
                                     startPoint: .leading, endPoint: .trailing))
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
