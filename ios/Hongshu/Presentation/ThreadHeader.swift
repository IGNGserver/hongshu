import SwiftUI

struct ThreadHeader: View {
    @Environment(ReaderStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: String
    let sender: String
    let latest: Message?
    @State private var showingInfo = false

    var body: some View {
        Button { showingInfo = true } label: {
            HStack(spacing: 6) {
                if !typeSize.isAccessibilitySize { SenderAvatar(title: title, compact: true) }
                VStack(spacing: 0) {
                    Text(verbatim: title).font(.headline)
                    if let latest, !typeSize.isAccessibilitySize, store.sims.count > 1 {
                        Text(verbatim: store.lineName(latest.receiver, on: latest.deviceID))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint("Conversation information")
        .accessibilityIdentifier("thread.header")
        .popover(isPresented: $showingInfo) {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignMetrics.spacing12) {
                    Text(verbatim: title).font(.headline)
                    if title != sender { Text(verbatim: sender) }
                    if let latest {
                        Divider()
                        Label(store.sourceLabel(latest), systemImage: "simcard")
                        Text(latest.receivedDate.formatted(date: .long, time: .standard))
                            .foregroundStyle(.secondary)
                        if latest.historical { Label("Imported history", systemImage: "clock.arrow.circlepath") }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .frame(idealWidth: 340, idealHeight: 240)
            .privacySensitive()
            .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationCompactAdaptation(.sheet)
        }
    }
}
