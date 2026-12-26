import SwiftUI

struct ThreadHeader: View {
    @Environment(ReaderStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    let peer: ResolvedPeer
    let sender: String
    let latest: Message?
    var focused: Message? = nil
    @State private var showingInfo = false

    var body: some View {
        Button { showingInfo = true } label: {
            HStack(spacing: 8) {
                if !typeSize.isAccessibilitySize {
                    SenderAvatar(title: peer.title, kind: peer.kind, compact: true)
                }
                Text(verbatim: peer.title)
                    .font(.headline)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint("Conversation information")
        .accessibilityIdentifier("thread.header")
        .popover(isPresented: $showingInfo) {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignMetrics.spacing12) {
                    Text(verbatim: peer.title).font(.headline)
                    if peer.title != sender {
                        Text(verbatim: sender)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let focused {
                        Divider()
                        Text("Selected message")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        sourceSummary(for: focused)
                    }
                    if let latest, latest.id != focused?.id {
                        Divider()
                        if focused != nil {
                            Text("Latest message")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        sourceSummary(for: latest)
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

    @ViewBuilder
    private func sourceSummary(for message: Message) -> some View {
        Label(store.sourceLabel(message), systemImage: "simcard")
        Text(message.receivedDate.formatted(date: .long, time: .standard))
            .foregroundStyle(.secondary)
        if message.historical {
            Label("Imported history", systemImage: "clock.arrow.circlepath")
        }
    }
}
