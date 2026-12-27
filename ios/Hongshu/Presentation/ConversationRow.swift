import SwiftUI

enum ConversationTimestamp {
    static func label(_ date: Date, now: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                           to: calendar.startOfDay(for: now)).day ?? -1
        switch days {
        case 0: return date.formatted(date: .omitted, time: .shortened)
        case 1: return String(localized: "Yesterday")
        case 2...6: return date.formatted(.dateTime.weekday(.wide))
        default:
            if calendar.isDate(now, equalTo: date, toGranularity: .year) {
                return date.formatted(.dateTime.month().day())
            }
            return date.formatted(date: .numeric, time: .omitted)
        }
    }
}

struct UnreadDot: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.designAccent) private var designAccent
    @Environment(\.readerReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    let visible: Bool

    var body: some View {
        Circle()
            .fill(HongshuTheme(scheme: scheme, accent: designAccent).unread)
            .frame(width: 8, height: 8)
            .overlay {
                if contrast == .increased { Circle().strokeBorder(Color.primary, lineWidth: 1) }
            }
            .opacity(visible ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: visible)
            .frame(width: 14)
            .accessibilityHidden(true)
    }
}

struct ConversationRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .headline) private var avatarScale: CGFloat = 39
    let title: String
    var identityKind: SenderIdentityKind = .knownContact
    let preview: String
    let date: Date
    let sourcePrefix: String?
    let unread: Bool
    let showChevron: Bool

    private var large: Bool { typeSize.isAccessibilitySize }

    static func textLeadingOffset(avatarScaledSize: CGFloat, large: Bool) -> CGFloat {
        large ? 20 : (14 + 6 + SenderAvatar.rowDiameter(for: avatarScaledSize) + 10)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            UnreadDot(visible: unread)
            if !large {
                SenderAvatar(title: title, kind: identityKind)
                    .padding(.leading, 6)
                    .padding(.trailing, 10)
            } else {
                Spacer().frame(width: 6)
            }
            VStack(alignment: .leading, spacing: 3) {
                let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
                layout {
                    Text(verbatim: title)
                        .font(.headline.weight(unread ? .bold : .semibold))
                        .lineLimit(large ? 2 : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    TimelineView(.everyMinute) { clock in
                        Text(verbatim: ConversationTimestamp.label(date, now: clock.date))
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
                    if showChevron && !large {
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                previewText
                    .font(.subheadline)
                    .lineLimit(large ? 4 : 2)
            }
            .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                dimensions[.leading]
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var previewText: some View {
        if let sourcePrefix, !sourcePrefix.isEmpty {
            Text(composedPreview(prefix: sourcePrefix))
        } else {
            Text(verbatim: preview)
                .foregroundStyle(.secondary)
        }
    }

    private func composedPreview(prefix: String) -> AttributedString {
        var result = AttributedString("\(prefix) · ")
        result.foregroundColor = Color(uiColor: .tertiaryLabel)
        var body = AttributedString(preview)
        body.foregroundColor = Color(uiColor: .secondaryLabel)
        result.append(body)
        return result
    }
}

struct PlaceholderConversationRow: View {
    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            Spacer().frame(width: 14)
            Circle()
                .fill(Color(.quaternarySystemFill))
                .frame(width: 39, height: 39)
                .padding(.leading, 6)
                .padding(.trailing, 10)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Capsule()
                        .fill(Color(.quaternarySystemFill))
                        .frame(width: 112, height: 14)
                    Spacer()
                    Capsule()
                        .fill(Color(.quaternarySystemFill))
                        .frame(width: 42, height: 12)
                }
                Capsule()
                    .fill(Color(.quaternarySystemFill))
                    .frame(width: 188, height: 12)
            }
            .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                dimensions[.leading]
            }
        }
        .padding(.vertical, 11)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
