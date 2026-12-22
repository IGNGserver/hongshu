import SwiftUI

struct MessageBubble: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.layoutDirection) private var direction
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.scenePhase) private var phase
    let item: Message
    let group: MessageGrouping
    let selected: Bool
    let inspect: () -> Void
    @State private var reveal = false
    @State private var copying = false
    @State private var failure: String?
    @State private var success = 0

    init(item: Message, group: MessageGrouping, selected: Bool, inspect: @escaping () -> Void) {
        self.item = item
        self.group = group
        self.selected = selected
        self.inspect = inspect
    }

    private var large: Bool { typeSize.isAccessibilitySize }
    private var alignment: HorizontalAlignment { item.sent ? .trailing : .leading }
    private var theme: HongshuTheme { HongshuTheme(scheme: scheme) }
    private var shape: MessageBubbleShape {
        MessageBubbleShape(group: group, tailOnRight: item.sent != (direction == .rightToLeft))
    }

    private var dateLabel: String {
        let calendar = Calendar.autoupdatingCurrent
        let date = item.receivedDate
        let day: String
        if calendar.isDateInToday(date) {
            day = String(localized: "Today")
        } else if calendar.isDateInYesterday(date) {
            day = String(localized: "Yesterday")
        } else {
            day = date.formatted(date: .abbreviated, time: .omitted)
        }
        return "\(day) \(date.formatted(date: .omitted, time: .shortened))"
    }

    var body: some View {
        VStack(spacing: 5) {
            if group.showTime {
                Text(verbatim: dateLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            if group.showSource {
                Label(store.sourceLabel(item), systemImage: "simcard")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: alignment, spacing: 2) {
                HStack(alignment: .bottom, spacing: 0) {
                    if item.sent && !large { info }
                    bubble
                    if !item.sent && !large { info }
                }
                if large { info }
                if group.ends {
                    Text(verbatim: "\(item.directionLabel) · \(item.receivedDate.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: item.sent ? .trailing : .leading)
        }
        .padding(.top, group.gap)
        .onChange(of: item.analysis) { reveal = false }
        .onChange(of: phase) { if phase != .active { reveal = false } }
        .alert("Unable to copy", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: failure ?? "") }
        .designHaptic(.success, trigger: success)
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 5) {
            if selected {
                Label("Selected message", systemImage: "scope").font(.footnote.weight(.semibold))
            }
            if item.containsCode {
                if reveal && phase == .active {
                    Text(verbatim: item.body).privacySensitive()
                    Text(verbatim: item.analysis.otp)
                        .font(.title2.monospacedDigit().weight(.medium))
                        .privacySensitive()
                }
                Button(reveal ? String(localized: "Hide verification code") : String(localized: "Reveal verification code")) {
                    reveal.toggle()
                }
                .frame(minHeight: 44)
                CodeControls(item: item)
            } else {
                Text(verbatim: item.body)
                    .font(.body)
                    .textSelection(.enabled)
            }
        }
        .foregroundStyle(item.sent ? theme.onAccent : Color.primary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .padding(item.sent ? .trailing : .leading, group.ends ? 6 : 0)
        .background(item.sent ? theme.outgoing : Color(.secondarySystemBackground), in: shape)
        .overlay {
            if selected || contrast == .increased {
                shape.strokeBorder(item.sent ? theme.onAccent : Color.primary, lineWidth: 2)
                if selected { shape.inset(by: -2).stroke(.tint, lineWidth: 1) }
            }
        }
        .contentShape(shape)
        .containerRelativeFrame(.horizontal, alignment: item.sent ? .trailing : .leading) { width, _ in
            min(520, (width - (large ? 0 : 44)) * (large ? 0.92 : 0.76))
        }
        .accessibilityElement(children: .contain)
        .accessibilitySortPriority(1)
        .accessibilityLabel(Text(verbatim: "\(item.directionLabel), \(item.receivedDate.formatted()), \(store.sourceLabel(item))"))
        .accessibilityAction(named: Text("Message details")) { inspect() }
    }

    private var info: some View {
        Button(action: inspect) {
            Label("Message details", systemImage: "info.circle")
                .labelStyle(.iconOnly)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("message.info")
        .contextMenu {
            Button("Message details", systemImage: "info.circle", action: inspect)
            if !item.containsCode || item.codeAvailable(at: scene.now == 0 ? store.now : scene.now) {
                Button(item.containsCode ? String(localized: "Copy code") : String(localized: "Copy text"),
                       systemImage: "doc.on.doc") { copy() }
                    .disabled(copying || phase != .active)
            }
        } preview: {
            Label("Message details", systemImage: "envelope").padding()
        }
    }

    private func copy() {
        guard !copying, phase == .active else { return }
        copying = true
        Task {
            defer { copying = false }
            do {
                try await store.copy(item, sceneID: scene.id, textOnly: !item.containsCode)
                success += 1
                UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
