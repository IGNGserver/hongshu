import Foundation
import XCTest

@testable import Hongshu

final class MessageGroupingTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func sample(_ id: Int64, _ time: Int64, device: String = "A", line: String = "L",
                        subscription: Int64 = 1, peer: String = "DEMO", sent: Bool = false,
                        code: Bool = false) -> Message {
        let analysis = Analysis(otp: code ? "synthetic" : "", expiresAt: 0, category: "",
                                manual: false, state: "complete", error: "", revision: 1)
        return Message(id: id, deviceID: device, receiver: line, sender: peer, body: "Synthetic",
                       timestamp: time, subscriptionID: subscription, contact: "", historical: false,
                       direction: sent ? "out" : "in", analysis: analysis, unreadCount: nil)
    }

    func testTimeAndPartyBoundaries() {
        let a = sample(1, 0)
        for t: Int64 in [0, 299_000, 300_000] {
            XCTAssertTrue(MessageGrouping.same(a, sample(2, t), calendar: utc))
        }
        for b in [sample(2, 301_000), sample(2, 1, line: "B"), sample(2, 1, device: "B"),
                  sample(2, 1, sent: true), sample(2, 1, peer: "OTHER"),
                  sample(2, 1, subscription: 2), sample(2, 1, code: true)] {
            XCTAssertFalse(MessageGrouping.same(a, b, calendar: utc))
        }
        XCTAssertFalse(MessageGrouping.same(sample(1, 86_399_999), sample(2, 86_400_000), calendar: utc))
    }

    func testOnlyNewestGetsTailAcrossPages() {
        let messages = [sample(3, 300_000), sample(2, 299_000), sample(1, 0)]
        let layout = MessageGrouping.layout(messages, filtered: false, calendar: utc)
        XCTAssertEqual(layout[1]?.starts, true)
        XCTAssertEqual(layout[1]?.ends, false)
        XCTAssertEqual(layout[2]?.starts, false)
        XCTAssertEqual(layout[2]?.ends, false)
        XCTAssertEqual(layout[3]?.ends, true)
        XCTAssertEqual(layout[3]?.gap, 2)
        let filtered = MessageGrouping.layout(messages, filtered: true, calendar: utc)
        XCTAssertTrue(filtered.values.allSatisfy { $0.starts && $0.ends })
        let mixed = MessageGrouping.layout([sample(4, 1_300_000), sample(3, 300_000),
                                            sample(2, 1, code: true), sample(1, 0)], filtered: false, calendar: utc)
        XCTAssertTrue(mixed.values.allSatisfy { $0.starts && $0.ends })
        XCTAssertEqual(mixed[4]?.showTime, true)
    }
}
