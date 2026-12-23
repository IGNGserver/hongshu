import Foundation

struct MessageGrouping: Equatable {
    let starts, ends, showTime, showSource: Bool
    let gap: CGFloat

    private static let groupInterval: Int64 = 5 * 60 * 1000
    private static let separatorInterval: Int64 = 15 * 60 * 1000

    static let isolated = Self(starts: true, ends: true, showTime: true, showSource: true, gap: 0)

    static func sameSource(_ a: Message, _ b: Message) -> Bool {
        a.deviceID == b.deviceID && a.receiver == b.receiver && a.subscriptionID == b.subscriptionID
    }

    static func same(_ a: Message, _ b: Message, calendar: Calendar = .current) -> Bool {
        !a.containsCode && !b.containsCode && a.sender == b.sender && a.direction == b.direction
            && sameSource(a, b) && b.timestamp >= a.timestamp && b.timestamp - a.timestamp <= groupInterval
            && calendar.isDate(a.receivedDate, inSameDayAs: b.receivedDate)
    }

    // Pages are newest first. Keep only the geometry keyed by the original scroll IDs.
    static func layout(_ items: [Message], filtered: Bool, calendar: Calendar = .current) -> [Int64: Self] {
        var result: [Int64: Self] = [:]
        var previous: Message?
        var starts = true
        for index in items.indices.reversed() {
            let item = items[index]
            let ends = filtered || index == 0 || !same(item, items[index - 1], calendar: calendar)
            let dayChanged = previous.map { !calendar.isDate($0.receivedDate, inSameDayAs: item.receivedDate) } ?? true
            let timeGap = previous.map { item.timestamp - $0.timestamp > separatorInterval } ?? false
            let changedLine = previous.map { !sameSource($0, item) } ?? true
            result[item.id] = Self(starts: starts, ends: ends, showTime: dayChanged || timeGap,
                                   showSource: dayChanged || changedLine, gap: previous == nil ? 0 : (starts ? DesignMetrics.spacing12 : DesignMetrics.spacing2))
            previous = item
            starts = ends
        }
        return result
    }
}
