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
                .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint("Conversation information")
        .accessibilityIdentifier("thread.header")
        .popover(isPresented: $showingInfo) {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: title).font(.headline)
                if title != sender { Text(verbatim: sender) }
                if let latest {
                    Label(store.sourceLabel(latest), systemImage: "simcard")
                    Text(latest.receivedDate, style: .date).foregroundStyle(.secondary)
                }
            }
            .padding()
            .privacySensitive()
            .presentationDetents([.medium, .large])
        }
    }
}
