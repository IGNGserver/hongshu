import Observation
import SwiftUI
import UIKit

@MainActor @Observable
final class CodeCopyController {
    private(set) var copying = false
    private(set) var copied = false
    private(set) var failure: String?
    private(set) var successTrigger = 0
    private(set) var failureTrigger = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeRequestID: UUID?

    func reset() {
        activeRequestID = nil
        activeTask?.cancel()
        activeTask = nil
        copying = false
        copied = false
        failure = nil
    }

    @discardableResult
    func resetIfChanged(from old: Message, to new: Message) -> Bool {
        guard old.id != new.id || old.scope != new.scope || old.sender != new.sender
            || old.direction != new.direction || old.body != new.body || old.analysis != new.analysis
        else { return false }
        reset()
        return true
    }

    func perform(item: Message, textOnly: Bool = false, store: ReaderStore, sceneID: UUID) {
        // The scene clock or an already-presented menu may predate expiry.
        guard textOnly ? !item.containsCode : item.codeAvailable(at: store.now) else { return }
        perform {
            try await store.copy(item, sceneID: sceneID, textOnly: textOnly)
        }
    }

    @discardableResult
    func perform(
        operation: @escaping @MainActor () async throws -> Void,
        announce: @escaping @MainActor (String) -> Void = { message in
            UIAccessibility.post(notification: .announcement, argument: message)
        },
        holdDuration: Duration = .seconds(2)
    ) -> Task<Void, Never>? {
        guard !copying else { return nil }
        activeTask?.cancel()
        let token = UUID()
        activeRequestID = token
        failure = nil
        copied = false
        copying = true
        activeTask = Task { @MainActor [weak self] in
            guard let self, self.activeRequestID == token else { return }
            defer {
                if self.activeRequestID == token {
                    self.copying = false
                    self.copied = false
                    self.activeRequestID = nil
                    self.activeTask = nil
                }
            }
            guard !Task.isCancelled else { return }
            do {
                try await operation()
                guard !Task.isCancelled, self.activeRequestID == token else { return }
                self.copying = false
                self.copied = true
                self.successTrigger += 1
                announce(String(localized: "Copied"))
                try? await Task.sleep(for: holdDuration)
            } catch {
                guard !Task.isCancelled, self.activeRequestID == token else { return }
                if !(error is CancellationError) {
                    self.failure = error.localizedDescription
                    self.failureTrigger += 1
                }
            }
        }
        return activeTask
    }
}

struct CodeCopyButton: View {
    @Environment(\.scenePhase) private var phase
    let controller: CodeCopyController
    var prominent = false
    let action: () -> Void

    var body: some View {
        let button = Button(action: action) {
            ZStack {
                Label("Copy code", systemImage: "doc.on.doc")
                    .hidden()
                    .accessibilityHidden(true)
                Label("Copied", systemImage: "checkmark")
                    .hidden()
                    .accessibilityHidden(true)
                if controller.copying {
                    ProgressView()
                        .controlSize(.small)
                } else if controller.copied {
                    Label("Copied", systemImage: "checkmark")
                } else {
                    Label("Copy code", systemImage: "doc.on.doc")
                }
            }
            .font(.subheadline.weight(.semibold))
            .frame(minWidth: DesignMetrics.minimumHitSize, minHeight: DesignMetrics.minimumHitSize)
            .contentShape(Rectangle())
        }
        .disabled(controller.copying || phase != .active)
        .accessibilityValue(controller.copied ? Text("Copied") : Text(""))
        .accessibilityLabel("Copy code")
        .accessibilityIdentifier(controller.copied ? "code.copied" : "code.copy")
        .designHaptic(.success, trigger: controller.successTrigger)

        if prominent {
            button.designPrimaryAction()
        } else {
            button.buttonStyle(.borderless)
        }
    }
}

enum CodeValidityDisplay {
    @ViewBuilder
    static func label(for item: Message, available: Bool) -> some View {
        if !available {
            Label("Expired", systemImage: "clock")
        } else if item.analysis.expiresAt > 0 {
            let expiry = Date(timeIntervalSince1970: Double(item.analysis.expiresAt) / 1000)
            Text("Expires \(expiry.formatted(date: .abbreviated, time: .shortened))")
        } else {
            Text("Expiry unknown")
        }
    }
}

struct ResultRow: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .headline) private var avatarScale: CGFloat = 39
    let item: Message
    let asMessage: Bool
    let filtered: Bool
    var activeQuery = MessageQuery()
    let selected: Bool
    let showChevron: Bool
    let open: () -> Void

    private var peer: ResolvedPeer {
        scene.resolvePeer(sender: item.sender, alias: item.contact, store: store)
    }

    private var unread: Int64 {
        asMessage ? (store.isUnread(item) ? 1 : 0) : item.unreadCount ?? 0
    }

    private var sourcePrefix: String? {
        store.shortRowSource(for: item, activeFilter: activeQuery)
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
        parts += [peer.title, item.receivedDate.formatted(), item.preview(hidden: store.hidePreviews),
                  store.sourceLabel(item)]
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let textLeading = ConversationRow.textLeadingOffset(
            avatarScaledSize: avatarScale,
            large: typeSize.isAccessibilitySize
        )
        VStack(alignment: .leading, spacing: 4) {
            Button(action: open) {
                ConversationRow(
                    title: peer.title,
                    identityKind: peer.kind,
                    preview: item.preview(hidden: store.hidePreviews),
                    date: item.receivedDate,
                    sourcePrefix: sourcePrefix,
                    unread: unread > 0,
                    showChevron: showChevron
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: spokenLabel))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint("Open conversation")
            .accessibilitySortPriority(1)
            .accessibilityIdentifier("result.open")
            if item.containsCode {
                CodeControls(item: item)
                    .padding(.leading, textLeading)
            }
        }
        .padding(.vertical, 10)
        .alignmentGuide(.listRowSeparatorLeading) { dimensions in
            dimensions[.leading] + textLeading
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
                if let shortSource = store.shortRowSource(for: item) {
                    Text(verbatim: shortSource)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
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
    private let externalController: CodeCopyController?
    @State private var ownedController = CodeCopyController()

    init(item: Message, controller: CodeCopyController? = nil) {
        self.item = item
        self.externalController = controller
    }

    private var controller: CodeCopyController {
        externalController ?? ownedController
    }

    private var available: Bool {
        item.codeAvailable(at: scene.now == 0 ? store.now : scene.now)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    controlsContent
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        controlsContent
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        controlsContent
                    }
                }
            }
            if let failure = controller.failure {
                DesignStatusBanner(message: failure, tone: .error)
            }
        }
        .designHaptic(.error, trigger: controller.failureTrigger)
        .onChange(of: item) { old, new in
            controller.resetIfChanged(from: old, to: new)
        }
        .onDisappear {
            if externalController == nil { controller.reset() }
        }
    }

    @ViewBuilder
    private var controlsContent: some View {
        if available {
            CodeCopyButton(controller: controller) {
                guard phase == .active, available else { return }
                controller.perform(item: item, store: store, sceneID: scene.id)
            }
        }
        CodeValidityDisplay.label(for: item, available: available)
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}
