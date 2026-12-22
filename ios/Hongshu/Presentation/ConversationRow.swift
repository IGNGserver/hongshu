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
    @Environment(\.readerReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    let visible: Bool

    var body: some View {
        Circle()
            .fill(HongshuTheme(scheme: scheme).unread)
            .frame(width: 10, height: 10)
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
    let title: String
    let preview: String
    let date: Date
    let source: String?
    let unread: Bool
    let showChevron: Bool

    private var large: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        HStack(spacing: 0) {
            UnreadDot(visible: unread)
            if !large {
                SenderAvatar(title: title)
                    .padding(.leading, 3)
                    .padding(.trailing, 10)
            }
            VStack(alignment: .leading, spacing: 3) {
                let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 5))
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
                Text(verbatim: preview)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(large ? 4 : 2)
                if let source {
                    Label(source, systemImage: "simcard")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(large ? nil : 1)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}
