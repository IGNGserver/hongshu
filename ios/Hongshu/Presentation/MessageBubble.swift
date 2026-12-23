import SwiftUI

/// Limit the proposal before measuring, so a short message keeps its intrinsic width.
/// The adjacent fixed-size detail button has already consumed its share of the row.
struct BubbleWidth: Layout {
    let large: Bool

    func limit(for available: CGFloat) -> CGFloat {
        let row = available + (large ? 0 : DesignMetrics.minimumHitSize)
        return max(0, min(available, DesignMetrics.bubbleMaxWidth, row * (large ? 0.92 : 0.78)))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = limit(for: proposal.width ?? DesignMetrics.bubbleMaxWidth)
        return subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: nil)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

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
    @State private var errors = 0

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
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: alignment, spacing: 2) {
                HStack(alignment: .bottom, spacing: 0) {
                    if item.sent && !large { info }
                    BubbleWidth(large: large) {
                        // Only the protected bubble delegates its entire surface to
                        // the menu. Plain body text keeps native text selection.
                        if item.containsCode {
                            bubble.contextMenu { actions } preview: { menuPreview }
                        } else {
                            bubble
                        }
                    }
                    if !item.sent && !large { info }
                }
                if large { info }
                if group.ends {
                    Text(verbatim: "\(item.directionLabel) · \(item.receivedDate.formatted(date: .omitted, time: .shortened))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, DesignMetrics.spacing8)
                        .contentShape(Rectangle())
                        .contextMenu { actions } preview: { menuPreview }
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(theme.destructive)
                        .accessibilityLabel("Unable to copy")
                        .accessibilityValue(Text(verbatim: failure))
                }
            }
            .frame(maxWidth: .infinity, alignment: item.sent ? .trailing : .leading)
        }
        .padding(.top, group.gap)
        .onChange(of: item.analysis) { reveal = false }
        .onChange(of: phase) { if phase != .active { reveal = false } }
        .designHaptic(.error, trigger: errors)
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
        .foregroundStyle(item.sent ? theme.onAccent : theme.onIncoming)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, DesignMetrics.bubbleHorizontalPadding)
        .padding(.vertical, DesignMetrics.bubbleVerticalPadding)
        .padding(item.sent ? .trailing : .leading, group.ends ? DesignMetrics.bubbleTailWidth : 0)
        .background(item.sent ? theme.outgoing : theme.incoming, in: shape)
        .overlay {
            if selected || contrast == .increased {
                shape.strokeBorder(item.sent ? theme.onAccent : theme.onIncoming, lineWidth: 2)
                if selected { shape.inset(by: -2).stroke(.tint, lineWidth: 1) }
            }
        }
        .contentShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilitySortPriority(1)
        .accessibilityLabel(Text(verbatim: "\(item.directionLabel), \(item.receivedDate.formatted()), \(store.sourceLabel(item))"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: Text("Message details")) { inspect() }
        .accessibilityActions {
            if canCopy { copyAction }
        }
    }

    private var info: some View {
        Button(action: inspect) {
            Label("Message details", systemImage: "info.circle")
                .labelStyle(.iconOnly)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(minWidth: DesignMetrics.minimumHitSize, minHeight: 46)
                .contentShape(Rectangle())
        }
        .fixedSize()
        .accessibilityIdentifier("message.info")
        .contextMenu { actions } preview: { menuPreview }
    }

    private var canCopy: Bool {
        !copying && phase == .active
            && (!item.containsCode || item.codeAvailable(at: scene.now == 0 ? store.now : scene.now))
    }

    private var copyAction: some View {
        Button(item.containsCode ? String(localized: "Copy code") : String(localized: "Copy text"),
               systemImage: "doc.on.doc", action: copy)
    }

    @ViewBuilder private var actions: some View {
        Button("Message details", systemImage: "info.circle", action: inspect)
        if canCopy { copyAction }
    }

    private var menuPreview: some View {
        Label("Message details", systemImage: "envelope").padding()
    }

    private func copy() {
        guard canCopy else { return }
        failure = nil
        copying = true
        Task {
            defer { copying = false }
            do {
                try await store.copy(item, sceneID: scene.id, textOnly: !item.containsCode)
                success += 1
                UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
            } catch {
                failure = error.localizedDescription
                errors += 1
            }
        }
    }
}
