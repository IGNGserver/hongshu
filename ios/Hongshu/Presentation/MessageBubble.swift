import SwiftUI
import UIKit

/// Limit the proposal before measuring, so a short message keeps its intrinsic width.
struct BubbleWidth: Layout {
    let large: Bool

    func limit(for available: CGFloat) -> CGFloat {
        max(0, min(available, DesignMetrics.bubbleMaxWidth, available * (large ? 0.92 : 0.78)))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = limit(for: proposal.width ?? DesignMetrics.bubbleMaxWidth)
        return subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: nil)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Gives the bubble the full row width proposal while allocating the remaining
/// horizontal blank space on the same row as a non-overlapping action target.
private struct MessageRowLayout: Layout {
    let sent: Bool
    let large: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let totalWidth = max(0, proposal.width ?? DesignMetrics.bubbleMaxWidth)
        let maxBubbleWidth = BubbleWidth(large: large).limit(for: totalWidth)
        let bubbleSize = subviews.first?.sizeThatFits(ProposedViewSize(width: maxBubbleWidth, height: nil)) ?? .zero
        return CGSize(width: totalWidth, height: max(bubbleSize.height, DesignMetrics.minimumHitSize))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let bubble = subviews.first else { return }
        let maxBubbleWidth = BubbleWidth(large: large).limit(for: bounds.width)
        let bubbleSize = bubble.sizeThatFits(ProposedViewSize(width: maxBubbleWidth, height: nil))
        let bubbleY = bounds.minY + (bounds.height - bubbleSize.height) / 2
        let blankWidth = max(0, bounds.width - bubbleSize.width)

        if sent {
            if subviews.count > 1 {
                subviews[1].place(
                    at: CGPoint(x: bounds.minX, y: bounds.minY),
                    proposal: ProposedViewSize(width: blankWidth, height: bounds.height)
                )
            }
            bubble.place(
                at: CGPoint(x: bounds.maxX - bubbleSize.width, y: bubbleY),
                proposal: ProposedViewSize(bubbleSize)
            )
        } else {
            bubble.place(
                at: CGPoint(x: bounds.minX, y: bubbleY),
                proposal: ProposedViewSize(bubbleSize)
            )
            if subviews.count > 1 {
                subviews[1].place(
                    at: CGPoint(x: bounds.minX + bubbleSize.width, y: bounds.minY),
                    proposal: ProposedViewSize(width: blankWidth, height: bounds.height)
                )
            }
        }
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
    @Environment(\.readerReduceMotion) private var reduceMotion
    let item: Message
    let group: MessageGrouping
    var sourceHeader: String? = nil
    var showSentOrigin = false
    let selected: Bool
    var newlyArrived = false
    let inspect: () -> Void
    @State private var reveal = false
    @State private var copyController = CodeCopyController()
    @State private var arrivalRevealed = true

    init(
        item: Message,
        group: MessageGrouping,
        sourceHeader: String? = nil,
        showSentOrigin: Bool = false,
        selected: Bool,
        newlyArrived: Bool = false,
        inspect: @escaping () -> Void
    ) {
        self.item = item
        self.group = group
        self.sourceHeader = sourceHeader
        self.showSentOrigin = showSentOrigin
        self.selected = selected
        self.newlyArrived = newlyArrived
        self.inspect = inspect
        self._arrivalRevealed = State(initialValue: !newlyArrived)
    }

    private var large: Bool { typeSize.isAccessibilitySize }
    private var alignment: HorizontalAlignment { item.sent ? .trailing : .leading }
    private var theme: HongshuTheme { HongshuTheme(scheme: scheme) }
    private var shape: MessageBubbleShape {
        MessageBubbleShape(group: group, tailOnRight: item.sent != (direction == .rightToLeft))
    }

    private var codeAvailable: Bool {
        item.codeAvailable(at: scene.now == 0 ? store.now : scene.now)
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

    private var spokenSummary: String {
        var parts = [
            item.directionLabel,
            item.receivedDate.formatted(),
            store.sourceLabel(item)
        ]
        if item.containsCode {
            parts.append(String(localized: "Verification code"))
            if !codeAvailable {
                parts.append(String(localized: "Expired"))
            } else if item.analysis.expiresAt > 0 {
                let expiry = Date(timeIntervalSince1970: Double(item.analysis.expiresAt) / 1000)
                parts.append(String(localized: "Expires \(expiry.formatted(date: .abbreviated, time: .shortened))"))
            } else {
                parts.append(String(localized: "Expiry unknown"))
            }
        } else {
            parts.append(item.body)
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(spacing: 5) {
            if group.showTime {
                Text(verbatim: dateLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
                    .accessibilityAddTraits(.isHeader)
            }
            if let sourceHeader, !sourceHeader.isEmpty {
                Label(sourceHeader, systemImage: "simcard")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: alignment, spacing: 3) {
                if showSentOrigin {
                    Text("Sent by source phone")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, DesignMetrics.spacing8)
                }

                MessageRowLayout(sent: item.sent, large: large) {
                    if item.containsCode {
                        bubbleSurface
                            .contextMenu { actions } preview: { menuPreview }
                    } else {
                        bubbleSurface
                    }
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(perform: inspect)
                        .contextMenu { actions } preview: { menuPreview }
                        .accessibilityHidden(true)
                }

                if let failure = copyController.failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(theme.destructive)
                        .padding(.horizontal, DesignMetrics.spacing4)
                        .accessibilityLabel("Unable to copy")
                        .accessibilityValue(Text(verbatim: failure))
                }
            }
            .frame(maxWidth: .infinity, alignment: item.sent ? .trailing : .leading)
        }
        .padding(.top, group.gap)
        .opacity(reduceMotion || arrivalRevealed ? 1 : 0)
        .offset(y: reduceMotion || arrivalRevealed ? 0 : 3)
        .onAppear {
            if !arrivalRevealed {
                if reduceMotion {
                    arrivalRevealed = true
                } else {
                    withAnimation(.easeOut(duration: 0.22)) {
                        arrivalRevealed = true
                    }
                }
            }
        }
        .onChange(of: newlyArrived) { _, fresh in
            if fresh, !reduceMotion {
                arrivalRevealed = false
                withAnimation(.easeOut(duration: 0.22)) {
                    arrivalRevealed = true
                }
            } else {
                arrivalRevealed = true
            }
        }
        .onChange(of: item.id) {
            reveal = false
            copyController.reset()
        }
        .onChange(of: item.analysis) { reveal = false }
        .onChange(of: phase) { if phase != .active { reveal = false } }
        .onDisappear { copyController.reset() }
        .designHaptic(.error, trigger: copyController.failureTrigger)
        .designHaptic(.success, trigger: copyController.successTrigger)
    }

    private var bubbleSurface: some View {
        VStack(alignment: .leading, spacing: item.containsCode ? 8 : 5) {
            if selected {
                Label("Selected message", systemImage: "scope")
                    .font(.footnote.weight(.semibold))
            }
            if item.containsCode {
                otpCardContent
            } else {
                Text(verbatim: item.body)
                    .font(.body)
                    .textSelection(.enabled)
            }
        }
        .foregroundStyle(item.sent ? theme.onAccent : theme.onIncoming)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, DesignMetrics.bubbleHorizontalPadding)
        .padding(.vertical, item.containsCode ? 11 : DesignMetrics.bubbleVerticalPadding)
        .padding(item.sent ? .trailing : .leading, group.ends ? DesignMetrics.bubbleTailWidth : 0)
        .background(item.sent ? theme.outgoing : theme.incoming, in: shape)
        .overlay {
            if selected || contrast == .increased {
                shape.strokeBorder(item.sent ? theme.onAccent : theme.onIncoming, lineWidth: 2)
                if selected { shape.inset(by: -2).stroke(.tint, lineWidth: 1) }
            }
        }
        .contentShape(shape)
        .onTapGesture {
            if !item.containsCode { inspect() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("message.bubble")
        .accessibilitySortPriority(1)
        .accessibilityLabel(Text(verbatim: spokenSummary))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: Text("Message details")) { inspect() }
        .accessibilityActions {
            if canCopy { copyAction }
        }
    }

    @ViewBuilder
    private var otpCardContent: some View {
        let headerTitle = Label("Verification code", systemImage: "number.square")
            .font(.subheadline.weight(.semibold))
        let validity = CodeValidityDisplay.label(for: item, available: codeAvailable)
            .font(.footnote)
            .foregroundStyle(.secondary)

        Group {
            if large {
                VStack(alignment: .leading, spacing: 4) {
                    headerTitle
                    validity
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        headerTitle
                        Spacer(minLength: 8)
                        validity
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        headerTitle
                        validity
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: inspect)

        if reveal && phase == .active {
            VStack(alignment: .leading, spacing: 6) {
                if !item.analysis.otp.isEmpty {
                    Text(verbatim: item.analysis.otp)
                        .font(.title2.monospacedDigit().weight(.semibold))
                        .privacySensitive()
                }
                Text(verbatim: item.body)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .privacySensitive()
            }
            .padding(.vertical, 2)
        }

        if large {
            VStack(alignment: .leading, spacing: 8) {
                otpButtons
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    otpButtons
                }
                VStack(alignment: .leading, spacing: 8) {
                    otpButtons
                }
            }
        }
    }

    @ViewBuilder
    private var otpButtons: some View {
        Button {
            guard phase == .active else { return }
            reveal.toggle()
        } label: {
            Label(
                reveal ? String(localized: "Hide") : String(localized: "Show"),
                systemImage: reveal ? "eye.slash" : "eye"
            )
            .font(.subheadline.weight(.medium))
            .frame(minWidth: DesignMetrics.minimumHitSize, minHeight: DesignMetrics.minimumHitSize)
            .contentShape(Rectangle())
        }
        .designSecondaryAction()
        .accessibilityLabel(reveal ? Text("Hide verification code") : Text("Reveal verification code"))
        .accessibilityIdentifier(reveal ? "code.hide" : "code.reveal")

        if codeAvailable {
            CodeCopyButton(controller: copyController, prominent: true, action: triggerCopy)
        }
    }

    private var canCopy: Bool {
        !copyController.copying && phase == .active && (!item.containsCode || codeAvailable)
    }

    private var copyAction: some View {
        Button(
            item.containsCode ? String(localized: "Copy code") : String(localized: "Copy text"),
            systemImage: "doc.on.doc",
            action: triggerCopy
        )
    }

    @ViewBuilder
    private var actions: some View {
        Button("Message details", systemImage: "info.circle", action: inspect)
        if canCopy { copyAction }
    }

    private var menuPreview: some View {
        Label("Message details", systemImage: "envelope").padding()
    }

    private func triggerCopy() {
        guard canCopy else { return }
        copyController.perform(
            item: item,
            textOnly: !item.containsCode,
            store: store,
            sceneID: scene.id
        )
    }
}
