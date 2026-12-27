import SwiftUI

struct MessageInspector: View {
    @Environment(ReaderStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var links: [MessageLink] = []
    @State private var opening: MessageLink?
    let item: Message

    init(item: Message) { self.item = item }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Peer", value: item.sender)
                    LabeledContent("Line", value: item.receiver)
                        .accessibilityIdentifier("details.line")
                    LabeledContent("Source", value: store.sourceName(item.deviceID))
                        .accessibilityIdentifier("details.source")
                    LabeledContent("Message date", value: item.receivedDate.formatted(date: .long, time: .standard))
                    LabeledContent("Direction") { Text(item.directionLabel) }
                    LabeledContent("Imported history") { Text(item.historical ? String(localized: "Yes") : String(localized: "No")) }
                    if let group = MessageGroup(rawValue: item.analysis.category), group != .all {
                        LabeledContent("Category", value: group.title)
                    }
                } footer: {
                    if item.sent { Text("The source phone sent this message.") }
                }
                if !item.containsCode, !links.isEmpty {
                    Section("HTTPS links") {
                        ForEach(links) { link in
                            Button {
                                opening = link
                            } label: {
                                Label(link.authority, systemImage: "arrow.up.right.square")
                            }
                            .confirmationDialog(
                                "Open an external link?",
                                isPresented: Binding(
                                    get: { opening?.id == link.id },
                                    set: { if !$0 && opening?.id == link.id { opening = nil } }
                                ),
                                titleVisibility: .visible,
                                presenting: opening?.id == link.id ? link : nil
                            ) { presented in
                                Button("Open \(presented.authority)") {
                                    if !item.containsCode, links.contains(where: { $0.id == presented.id }) {
                                        openURL(presented.id)
                                    }
                                }
                                Button("Cancel", role: .cancel) {}
                            } message: { presented in
                                Text("The destination \(presented.authority) will receive the full link, which may contain personal information.")
                            }
                        }
                    }
                }
            }
            .task(id: item) {
                opening = nil
                links = []
                guard !item.containsCode, item.body.localizedCaseInsensitiveContains("https://") else { return }
                let body = item.body
                let result = await Task.detached(priority: .utility) {
                    Self.detectLinks(in: body)
                }.value
                if !Task.isCancelled { links = result }
            }
            .navigationTitle("Message details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .tint(.primary)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("details.close")
                }
            }
        }
        .privacySensitive()
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private nonisolated static func detectLinks(in text: String) -> [MessageLink] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var seen = Set<URL>()
        return matches.compactMap { match in
            guard let url = match.url, seen.insert(url).inserted else { return nil }
            return MessageLink(url)
        }
    }
}
