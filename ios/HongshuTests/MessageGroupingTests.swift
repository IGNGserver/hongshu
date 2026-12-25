import Foundation
import SwiftUI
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
        for b in [sample(2, 300_001), sample(2, 301_000), sample(2, 1, line: "B"), sample(2, 1, device: "B"),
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

    func testTimeAndSourceSeparatorsAreIndependent() {
        let messages = [sample(5, 86_400_000), sample(4, 1_800_002, line: "B"),
                        sample(3, 900_001, line: "B"), sample(2, 900_000), sample(1, 0)]
        let layout = MessageGrouping.layout(messages, filtered: false, calendar: utc)
        XCTAssertEqual(layout[2]?.showTime, false)
        XCTAssertEqual(layout[3]?.showSource, true)
        XCTAssertEqual(layout[3]?.showTime, false)
        XCTAssertEqual(layout[4]?.showSource, false)
        XCTAssertEqual(layout[4]?.showTime, true)
        XCTAssertEqual(layout[5]?.showSource, true)
        XCTAssertEqual(layout[5]?.showTime, true)
    }

    @MainActor
    func testBubbleTailMirrorsAndOnlyAppearsAtGroupEnd() {
        let bounds = CGRect(x: 0, y: 0, width: 140, height: 50)
        let right = MessageBubbleShape(group: .isolated, tailOnRight: true).path(in: bounds)
        let left = MessageBubbleShape(group: .isolated, tailOnRight: false).path(in: bounds)
        let first = MessageGrouping(starts: true, ends: false, showTime: true, showSource: true, gap: 0)
        let plain = MessageBubbleShape(group: first, tailOnRight: true).path(in: bounds)
        let point = CGPoint(x: 136, y: 49)
        XCTAssertTrue(right.contains(point))
        XCTAssertTrue(left.contains(CGPoint(x: 4, y: 49)))
        XCTAssertFalse(left.contains(point))
        XCTAssertFalse(plain.contains(point))
    }

    @MainActor
    func testTinyBoundsAndWidthBudget() {
        let tiny = CGRect(x: 2, y: 3, width: 2, height: 3)
        let shape = MessageBubbleShape(group: .isolated, tailOnRight: false)
        XCTAssertTrue(shape.inset(by: 2).path(in: tiny).isEmpty)
        XCTAssertTrue(tiny.contains(shape.path(in: tiny).boundingRect))
        XCTAssertEqual(BubbleWidth(large: false).limit(for: 80), 62.4, accuracy: 0.001)
        XCTAssertEqual(BubbleWidth(large: false).limit(for: 356), 277.68, accuracy: 0.001)
        XCTAssertEqual(BubbleWidth(large: false).limit(for: 400), 312, accuracy: 0.001)
        XCTAssertEqual(BubbleWidth(large: true).limit(for: 400), 368, accuracy: 0.001)
        XCTAssertEqual(BubbleWidth(large: true).limit(for: 1200), 520)
    }

    func testThreadSourceHeadersDeduplicateSameRouteAndMarkTransitions() {
        let devices = [
            Device(id: "A", name: "Phone A", kind: "android", admin: false, upload: true, notify: false, revoked: false, createdAt: 1),
            Device(id: "B", name: "Phone B", kind: "android", admin: false, upload: true, notify: false, revoked: false, createdAt: 1)
        ]
        let dualSims = [
            SIM(deviceID: "A", phone: "+10001", label: "Home", subscriptionID: 1),
            SIM(deviceID: "A", phone: "+10002", label: "Work", subscriptionID: 2)
        ]
        // A -> B -> A shows 3 concise labels.
        let aba = [sample(1, 0, line: "+10001", subscription: 1),
                   sample(2, 60_000, line: "+10002", subscription: 2),
                   sample(3, 120_000, line: "+10001", subscription: 1)]
        let abaHeaders = aba.enumerated().map { index, msg in
            SourceFormatting.threadHeader(
                for: msg,
                previous: index > 0 ? aba[index - 1] : nil,
                allLoaded: aba,
                moreEarlier: false,
                query: MessageQuery(sender: "DEMO"),
                isolatedFocus: false,
                devices: [devices[0]],
                sims: dualSims
            )
        }
        XCTAssertEqual(abaHeaders, ["Home", "Work", "Home"])

        // Same line across days updates only time, not repeating the source header.
        let crossDay = [sample(1, 0, line: "+10001", subscription: 1),
                        sample(2, 86_400_000, line: "+10001", subscription: 1)]
        XCTAssertEqual(
            SourceFormatting.threadHeader(
                for: crossDay[1], previous: crossDay[0], allLoaded: crossDay, moreEarlier: false,
                query: MessageQuery(sender: "DEMO"), isolatedFocus: false, devices: [devices[0]], sims: dualSims
            ),
            nil
        )

        // Same phone number moved to another SIM slot triggers a source transition.
        let slotSwitch = [sample(1, 0, line: "+10001", subscription: 1),
                          sample(2, 60_000, line: "+10001", subscription: 2)]
        XCTAssertEqual(
            SourceFormatting.threadHeader(
                for: slotSwitch[1], previous: slotSwitch[0], allLoaded: slotSwitch, moreEarlier: false,
                query: MessageQuery(sender: "DEMO"), isolatedFocus: false, devices: [devices[0]], sims: dualSims
            ),
            "Home"
        )

        // Single-phone single-SIM unambiguous thread omits even the initial header, unless partial or historical.
        let singleSim = [SIM(deviceID: "A", phone: "+10001", label: "Home", subscriptionID: 1)]
        let oneMsg = [sample(1, 0, line: "+10001", subscription: 1)]
        XCTAssertNil(
            SourceFormatting.threadHeader(
                for: oneMsg[0], previous: nil, allLoaded: oneMsg, moreEarlier: false,
                query: MessageQuery(sender: "DEMO"), isolatedFocus: false, devices: [devices[0]], sims: singleSim
            )
        )
        XCTAssertEqual(
            SourceFormatting.threadHeader(
                for: oneMsg[0], previous: nil, allLoaded: oneMsg, moreEarlier: true,
                query: MessageQuery(sender: "DEMO"), isolatedFocus: false, devices: [devices[0]], sims: singleSim
            ),
            "Home"
        )

        // Duplicate SIM labels across two devices disambiguate with device name.
        let duplicateLabels = [
            SIM(deviceID: "A", phone: "+10001", label: "Main", subscriptionID: 1),
            SIM(deviceID: "B", phone: "+10009", label: "Main", subscriptionID: 1)
        ]
        XCTAssertEqual(
            SourceFormatting.shortLine(deviceID: "B", receiver: "+10009", devices: devices, sims: duplicateLabels),
            "Phone B · Main"
        )
    }
}
