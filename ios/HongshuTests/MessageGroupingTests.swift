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

        for (width, large) in [(320.0, false), (320.0, true), (390.0, false), (390.0, true), (720.0, true)] {
            let host = UIHostingController(
                rootView: BubbleWidth(large: large) {
                    Text(verbatim: "1")
                        .frame(
                            minWidth: DesignMetrics.minimumHitSize,
                            minHeight: DesignMetrics.minimumHitSize,
                            alignment: .leading
                        )
                }
            )
            let measured = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
            XCTAssertGreaterThanOrEqual(measured.width, DesignMetrics.minimumHitSize)
            XCTAssertLessThanOrEqual(measured.width, BubbleWidth(large: large).limit(for: width))
            XCTAssertGreaterThanOrEqual(measured.height, DesignMetrics.minimumHitSize)
        }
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
        let sources = SourceFormatting(devices: [devices[0]], sims: dualSims, allLoaded: aba)
        let abaHeaders = aba.enumerated().map { index, msg in
            sources.threadHeader(for: msg, previous: index > 0 ? aba[index - 1] : nil,
                                 moreEarlier: false, isolatedFocus: false)
        }
        XCTAssertEqual(abaHeaders, ["Home", "Work", "Home"])

        // Same line across days updates only time, not repeating the source header.
        let crossDay = [sample(1, 0, line: "+10001", subscription: 1),
                        sample(2, 86_400_000, line: "+10001", subscription: 1)]
        XCTAssertEqual(
            SourceFormatting(devices: [devices[0]], sims: dualSims, allLoaded: crossDay)
                .threadHeader(for: crossDay[1], previous: crossDay[0], moreEarlier: false, isolatedFocus: false),
            nil
        )

        // Same phone number moved to another SIM slot triggers a source transition.
        let slotSwitch = [sample(1, 0, line: "+10001", subscription: 1),
                          sample(2, 60_000, line: "+10001", subscription: 2)]
        XCTAssertEqual(
            SourceFormatting(devices: [devices[0]], sims: dualSims, allLoaded: slotSwitch)
                .threadHeader(for: slotSwitch[1], previous: slotSwitch[0], moreEarlier: false, isolatedFocus: false),
            "Home"
        )

        // Single-phone single-SIM unambiguous thread omits even the initial header, unless partial or historical.
        let singleSim = [SIM(deviceID: "A", phone: "+10001", label: "Home", subscriptionID: 1)]
        let oneMsg = [sample(1, 0, line: "+10001", subscription: 1)]
        let single = SourceFormatting(devices: [devices[0]], sims: singleSim, allLoaded: oneMsg)
        XCTAssertNil(single.threadHeader(for: oneMsg[0], previous: nil, moreEarlier: false, isolatedFocus: false))
        XCTAssertEqual(single.threadHeader(for: oneMsg[0], previous: nil, moreEarlier: true, isolatedFocus: false), "Home")

        // Duplicate SIM labels across two devices disambiguate with device name.
        let duplicateLabels = [
            SIM(deviceID: "A", phone: "+10001", label: "Main", subscriptionID: 1),
            SIM(deviceID: "B", phone: "+10009", label: "Main", subscriptionID: 1)
        ]
        XCTAssertEqual(
            SourceFormatting(devices: devices, sims: duplicateLabels)
                .shortLine(deviceID: "B", receiver: "+10009"),
            "Phone B · Main"
        )
    }

    func testShortLineTruncatesLongNamesBeforeLineAndTailDisambiguators() {
        // Long device names that differ only at the end still preserve both disambiguation and line label.
        let numberedPhones = [
            Device(id: "p1", name: "My Primary Android Phone 1", kind: "android",
                   admin: false, upload: true, notify: false, revoked: false, createdAt: 1),
            Device(id: "p2", name: "My Primary Android Phone 2", kind: "android",
                   admin: false, upload: true, notify: false, revoked: false, createdAt: 1)
        ]
        let duplicateMain = [
            SIM(deviceID: "p1", phone: "+12025550101", label: "Main", subscriptionID: 1),
            SIM(deviceID: "p2", phone: "+12025550102", label: "Main", subscriptionID: 1)
        ]
        let phoneSources = SourceFormatting(devices: numberedPhones, sims: duplicateMain)
        let phoneOneMain = phoneSources.shortLine(deviceID: "p1", receiver: "+12025550101")
        let phoneTwoMain = phoneSources.shortLine(deviceID: "p2", receiver: "+12025550102")
        XCTAssertLessThanOrEqual(phoneOneMain.count, 20)
        XCTAssertLessThanOrEqual(phoneTwoMain.count, 20)
        XCTAssertTrue(phoneOneMain.hasSuffix("· Main"), "Unexpected label: \(phoneOneMain)")
        XCTAssertTrue(phoneTwoMain.hasSuffix("· Main"), "Unexpected label: \(phoneTwoMain)")
        XCTAssertNotEqual(phoneOneMain, phoneTwoMain)

        // Same device with two long identically labeled SIMs preserves tail digits.
        let samePhoneLongLabels = [
            SIM(deviceID: "p1", phone: "+12025550101", label: "China Mobile Primary Business Card", subscriptionID: 1),
            SIM(deviceID: "p1", phone: "+12025550102", label: "China Mobile Primary Business Card", subscriptionID: 2)
        ]
        let simSources = SourceFormatting(devices: [numberedPhones[0]], sims: samePhoneLongLabels)
        let simOne = simSources.shortLine(deviceID: "p1", receiver: "+12025550101")
        let simTwo = simSources.shortLine(deviceID: "p1", receiver: "+12025550102")
        XCTAssertLessThanOrEqual(simOne.count, 20)
        XCTAssertLessThanOrEqual(simTwo.count, 20)
        XCTAssertTrue(simOne.hasSuffix("· 0101"), "Unexpected label: \(simOne)")
        XCTAssertTrue(simTwo.hasSuffix("· 0102"), "Unexpected label: \(simTwo)")
        XCTAssertNotEqual(simOne, simTwo)

        // Two long device names that match at both prefix and suffix fall back to tail-digit disambiguation.
        let collidingPhones = [
            Device(id: "c1", name: "Corporate Fleet Android Alpha Model", kind: "android",
                   admin: false, upload: true, notify: false, revoked: false, createdAt: 1),
            Device(id: "c2", name: "Corporate Fleet Android Bravo Model", kind: "android",
                   admin: false, upload: true, notify: false, revoked: false, createdAt: 1)
        ]
        let collidingMain = [
            SIM(deviceID: "c1", phone: "+12025550101", label: "Main", subscriptionID: 1),
            SIM(deviceID: "c2", phone: "+12025550102", label: "Main", subscriptionID: 1)
        ]
        let fleetSources = SourceFormatting(devices: collidingPhones, sims: collidingMain)
        let fleetOne = fleetSources.shortLine(deviceID: "c1", receiver: "+12025550101")
        let fleetTwo = fleetSources.shortLine(deviceID: "c2", receiver: "+12025550102")
        XCTAssertLessThanOrEqual(fleetOne.count, 20)
        XCTAssertLessThanOrEqual(fleetTwo.count, 20)
        XCTAssertTrue(fleetOne.contains("· Main · 0101"), "Unexpected label: \(fleetOne)")
        XCTAssertTrue(fleetTwo.contains("· Main · 0102"), "Unexpected label: \(fleetTwo)")
        XCTAssertNotEqual(fleetOne, fleetTwo)

        // All three components compete for the same 20-character budget.
        let longLabel = "Primary Business Card"
        let longLines = collidingMain.map {
            SIM(deviceID: $0.deviceID, phone: $0.phone, label: longLabel, subscriptionID: 1)
        }
        let compact = SourceFormatting(devices: collidingPhones, sims: longLines)
            .shortLine(deviceID: "c1", receiver: longLines[0].phone)
        XCTAssertLessThanOrEqual(compact.count, 20)
        XCTAssertTrue(compact.hasSuffix("· 0101"))

        // Unlabeled SIMs with colliding tail digits across long-named devices keep the tail digits intact.
        let unlabeled = [
            SIM(deviceID: "p1", phone: "+12025550101", label: "", subscriptionID: 1),
            SIM(deviceID: "p2", phone: "+13035550101", label: "", subscriptionID: 1)
        ]
        let unlabeledSources = SourceFormatting(devices: numberedPhones, sims: unlabeled)
        let unlabeledOne = unlabeledSources.shortLine(deviceID: "p1", receiver: "+12025550101")
        let unlabeledTwo = unlabeledSources.shortLine(deviceID: "p2", receiver: "+13035550101")
        XCTAssertLessThanOrEqual(unlabeledOne.count, 20)
        XCTAssertLessThanOrEqual(unlabeledTwo.count, 20)
        XCTAssertTrue(unlabeledOne.hasSuffix("· 0101"), "Unexpected label: \(unlabeledOne)")
        XCTAssertTrue(unlabeledTwo.hasSuffix("· 0101"), "Unexpected label: \(unlabeledTwo)")
        XCTAssertNotEqual(unlabeledOne, unlabeledTwo)
    }

    func testShortLinesCompareFinalNamesWithinScopeAndBreakTiesStably() {
        let lines = [
            SIM(deviceID: "A", phone: "+12025550101", label: "Corporate Mobile 1001", subscriptionID: 1),
            SIM(deviceID: "A", phone: "+13035550101", label: "Corporate Mobile 2001", subscriptionID: 2),
            SIM(deviceID: "A", phone: "+14045550101", label: "Main", subscriptionID: 3),
            SIM(deviceID: "A", phone: "+15055550101", label: "Main", subscriptionID: 4),
            SIM(deviceID: "A", phone: "+16065550101", label: "", subscriptionID: 5),
            SIM(deviceID: "A", phone: "+17075550101", label: "  ", subscriptionID: 6),
            SIM(deviceID: "A", phone: "+18085550101", label: "Main · 0101", subscriptionID: 7),
            SIM(deviceID: "A", phone: "+19095550101", label: "👨‍👩‍👧‍👦长线路名称相同相同相同相同甲相同相同相同", subscriptionID: 8),
            SIM(deviceID: "A", phone: "+19195550101", label: "👨‍👩‍👧‍👦长线路名称相同相同相同相同乙相同相同相同", subscriptionID: 9)
        ]
        func names(_ sims: [SIM]) -> [String] {
            let sources = SourceFormatting(devices: [], sims: sims, activeFilter: MessageQuery(device: "A"))
            return lines.map { sources.shortLine(deviceID: "A", receiver: $0.phone) }
        }
        let rendered = names(lines)
        XCTAssertTrue(rendered[0].hasSuffix("1001"))
        XCTAssertTrue(rendered[1].hasSuffix("2001"))
        XCTAssertTrue(rendered[2...6].allSatisfy { $0.contains("0101") })
        XCTAssertTrue(rendered.allSatisfy { $0.count <= 20 })
        XCTAssertEqual(Set(rendered).count, lines.count)
        XCTAssertEqual(rendered, names(lines.reversed()))
        let other = SIM(deviceID: "B", phone: "+10000000000", label: "Main", subscriptionID: 1)
        XCTAssertEqual(rendered, names(lines + [other]))
    }

    func testHistoricalRoutesDisambiguateAcrossPhonesAndWithinOnePhone() throws {
        let devices = ["A", "B"].map {
            Device(id: $0, name: $0, kind: "android", admin: false,
                   upload: true, notify: false, revoked: false, createdAt: 1)
        }
        let current = [
            SIM(deviceID: "A", phone: "+12025550101", label: "Home", subscriptionID: 1),
            SIM(deviceID: "B", phone: "+12025550102", label: "Work", subscriptionID: 2)
        ]
        let a = sample(1, 0, line: "+12025551234")
        let b = sample(2, 1, device: "B", line: "+13035551234")
        let c = sample(3, 2, line: "+14045551234")
        let repeatA = sample(4, 3, line: a.receiver, subscription: 9)
        let across = SourceFormatting(devices: devices, sims: current, allLoaded: [a, b])
        let first = try XCTUnwrap(across.rowPrefix(for: a))
        let second = try XCTUnwrap(across.rowPrefix(for: b))
        XCTAssertTrue(first.hasPrefix("A · "))
        XCTAssertTrue(second.hasPrefix("B · "))
        XCTAssertEqual(first, across.threadHeader(for: a, previous: nil, moreEarlier: false, isolatedFocus: false))
        XCTAssertEqual(second, across.threadHeader(for: b, previous: a, moreEarlier: false, isolatedFocus: false))

        let messages = [a, b, c, repeatA]
        let all = SourceFormatting(devices: devices, sims: current, allLoaded: messages)
        let reordered = SourceFormatting(devices: devices.reversed(), sims: current.reversed(),
                                         allLoaded: messages.reversed())
        let labels = try messages.map { try XCTUnwrap(all.rowPrefix(for: $0)) }
        XCTAssertEqual(labels[0], labels[3])
        XCTAssertEqual(Set(labels).count, 3)
        XCTAssertEqual(labels, messages.compactMap { reordered.rowPrefix(for: $0) })
        XCTAssertTrue(labels.allSatisfy { $0.count <= 20 && $0.contains("1234") && !$0.contains("51234") })

        let scoped = SourceFormatting(devices: devices, sims: current, allLoaded: messages,
                                      activeFilter: MessageQuery(device: "A"))
        let home = try XCTUnwrap(scoped.rowPrefix(for: a))
        let other = try XCTUnwrap(scoped.rowPrefix(for: c))
        XCTAssertNotEqual(home, other)
        XCTAssertTrue(home.hasSuffix("#1") && other.hasSuffix("#2"))
        XCTAssertEqual(other, scoped.threadHeader(for: c, previous: a, moreEarlier: true, isolatedFocus: false))
    }

    func testMissingMetadataDoesNotRetireLinesBeforeSyncOrAfterCacheClear() {
        let item = sample(1, 0, line: "+12025550000")
        let sim = SIM(deviceID: "A", phone: item.receiver, label: "Home", subscriptionID: 1)
        let tail = "0000"
        let past = String(localized: "Past line \(tail)")
        let inventories: [([SIM]?, String)] = [(nil, tail), ([sim], "Home"), (nil, tail), ([], past)]
        for (sims, expected) in inventories {
            let sources = SourceFormatting(devices: [], sims: sims, allLoaded: [item])
            XCTAssertEqual(sources.threadHeader(for: item, previous: nil, moreEarlier: true, isolatedFocus: true), expected)
            XCTAssertEqual(sources.rowPrefix(for: item), sims == [sim] ? nil : expected)
        }
        let unknown = sample(2, 1, line: "")
        XCTAssertEqual(SourceFormatting(devices: [], sims: nil, allLoaded: [unknown]).rowPrefix(for: unknown),
                       String(localized: "Unknown line"))
    }
}
