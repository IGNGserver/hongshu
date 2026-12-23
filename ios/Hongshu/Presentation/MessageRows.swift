import SwiftUI
import UIKit

struct ResultRow: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    let item: Message
    let asMessage: Bool
    let filtered: Bool
    let selected: Bool
    let showChevron: Bool
    let open: () -> Void

    private var title: String { scene.title(for: item.sender, alias: item.contact, store: store) }
    private var unread: Int64 {
        asMessage ? (store.isUnread(item) ? 1 : 0) : item.unreadCount ?? 0
    }

    private var sourceTag: String? {
        guard filtered || item.containsCode || store.sourceDevices.count > 1 || store.sims.count > 1 else {
            return nil
        }
        let line = store.lines(on: item.deviceID).first { $0.phone == item.receiver }
        let label = line.flatMap { $0.label.isEmpty ? nil : $0.label }
        return [store.sourceName(item.deviceID), label ?? store.lineName(item.receiver, on: item.deviceID)]
            .joined(separator: " · ")
    }

    private var spokenLabel: String {
        var parts = [String]()
        if unread > 0 {
            if asMessage {
                parts.append(String(localized: "Unread"))
            } else {
                parts.append(filtered ? String(localized: "Unread in entire conversation · \(unread)")
                                      : String(localized: "Unread · \(unread)"))
            }
        }
        parts += [title, item.receivedDate.formatted(), item.preview(hidden: store.hidePreviews),
                  store.sourceLabel(item)]
        return parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button(action: open) {
                ConversationRow(title: title, preview: item.preview(hidden: store.hidePreviews),
                                date: item.receivedDate, source: sourceTag, unread: unread > 0,
                                showChevron: showChevron)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: spokenLabel))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint("Open conversation")
            .accessibilitySortPriority(1)
            .accessibilityIdentifier("result.open")
            if item.containsCode {
                CodeControls(item: item)
                    .padding(.leading, 14)
            }
        }
        .padding(.vertical, 9)
    }
}

struct ArrivalHint: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    let item: Message
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button(action: open) {
                    Label("New message", systemImage: "envelope.badge")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                Button {
                    store.dismissSuggestion()
                } label: {
                    Label("Dismiss", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.borderless)
            if item.containsCode {
                Text(verbatim: scene.title(for: item.sender, alias: item.contact, store: store))
                    .font(.headline)
                Text(verbatim: store.sourceLabel(item))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                CodeControls(item: item)
            }
        }
    }
}

struct CodeControls: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    let item: Message
    @State private var copying = false
    @State private var copied = false
    @State private var copySuccess = 0
    @State private var copyFailure = 0
    @State private var failure: String?

    init(item: Message) { self.item = item }

    private var available: Bool {
        item.codeAvailable(at: scene.now == 0 ? store.now : scene.now)
    }

    var body: some View {
        let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(spacing: 10))
        VStack(alignment: .leading, spacing: 4) {
            layout {
                if available {
                    Button(action: copyCode) {
                        if copying && !copied {
                            ProgressView().frame(minWidth: 44, minHeight: 44)
                        } else if copied {
                            Label("Copied", systemImage: "checkmark")
                                .frame(minWidth: 44, minHeight: 44)
                        } else {
                            Label("Copy code", systemImage: "doc.on.doc")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(copying || phase != .active)
                    .accessibilityValue(copied ? Text("Copied") : Text(""))
                    .accessibilityLabel("Copy code")
                    .accessibilityIdentifier(copied ? "code.copied" : "code.copy")
                    .designHaptic(.success, trigger: copySuccess)
                }
                validity
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let failure {
                DesignStatusBanner(message: failure, tone: .error)
            }
        }
        .designHaptic(.error, trigger: copyFailure)
    }

    @ViewBuilder private var validity: some View {
        if !available {
            Text("Expired")
        } else if item.analysis.expiresAt > 0 {
            let expiry = Date(timeIntervalSince1970: Double(item.analysis.expiresAt) / 1000)
            Text("Expires \(expiry.formatted(date: .abbreviated, time: .shortened))")
        } else {
            Text("Expiry unknown")
        }
    }

    private func copyCode() {
        guard !copying, phase == .active, available else { return }
        failure = nil
        copying = true
        Task {
            defer { copying = false }
            do {
                try await store.copy(item, sceneID: scene.id)
                copySuccess += 1
                copied = true
                UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
                try? await Task.sleep(for: .seconds(2))
                copied = false
            } catch {
                copyFailure += 1
                failure = error.localizedDescription
            }
        }
    }
}
