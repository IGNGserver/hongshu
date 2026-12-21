import SwiftUI
import UIKit

struct ResultRow: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .headline) private var diameter: CGFloat = 40
    let item: Message
    let asMessage: Bool
    let filtered: Bool
    let selected: Bool
    let open: () -> Void

    private var title: String { scene.title(for: item.sender, alias: item.contact, store: store) }
    private var unread: Int64 {
        asMessage ? (store.isUnread(item) ? 1 : 0) : item.unreadCount ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button(action: open) {
                HStack(alignment: .top, spacing: 12) {
                    if !typeSize.isAccessibilitySize {
                        Group {
                            if let first = title.first, first.isLetter {
                                Text(verbatim: String(first))
                            } else {
                                Image(systemName: "person.fill")
                            }
                        }
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .frame(width: diameter, height: diameter)
                        .background(Color(.secondarySystemBackground), in: Circle())
                        .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                name.fixedSize(horizontal: true, vertical: false)
                                Spacer()
                                date.fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                name
                                date
                            }
                        }
                        Text(verbatim: item.preview(hidden: store.hidePreviews))
                            .font(.subheadline)
                            .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                        Label(store.sourceLabel(item), systemImage: "simcard")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if unread > 0 {
                            unreadLabel
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tint)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    if selected {
                        Image(systemName: "checkmark")
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint("Open conversation")
            .accessibilityIdentifier("result.open")
            if item.containsCode {
                CodeControls(item: item)
            }
        }
        .padding(.vertical, 4)
    }

    private var name: some View {
        Text(verbatim: title).font(.headline)
    }

    private var date: some View {
        Text(item.receivedDate, format: .dateTime.month().day().hour().minute())
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private var unreadLabel: some View {
        if asMessage {
            Text("Unread")
        } else if filtered {
            Text("Unread in entire conversation · \(unread)")
        } else {
            Text("Unread · \(unread)")
        }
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
        layout {
            if available {
                Button(action: copyCode) {
                    if copied {
                        Label("Copied", systemImage: "checkmark")
                            .frame(minWidth: 44, minHeight: 44)
                    } else {
                        Label("Copy code", systemImage: "doc.on.doc")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(copying || phase != .active)
                .accessibilityLabel("Copy code")
                .accessibilityIdentifier(copied ? "code.copied" : "code.copy")
                .designHaptic(.success, trigger: copied)
            }
            validity
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .alert(
            "Unable to copy",
            isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: failure ?? "")
        }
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
        copying = true
        Task {
            defer { copying = false }
            do {
                try await store.copy(item, sceneID: scene.id)
                copied = true
                UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
                try? await Task.sleep(for: .seconds(2))
                copied = false
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
