import Foundation
import XCTest
@testable import Hongshu

enum Sample {
    static let time: Int64 = 1_830_000_000_000
    static let viewer = Device(id: "viewer", name: "Reader", kind: "ios", admin: false, upload: false,
                               notify: false, revoked: false, createdAt: time)
    static func info(epoch: Int64 = 7, head: Int64 = 0, ai: Bool = false, analysis: Int64 = 0,
                     features: [String] = ["ios_viewer", "read_expected_epoch"],
                     mode: String? = "generic") -> HubInfo {
        HubInfo(device: viewer, cursor: head, epoch: epoch, title: "Demo", version: "1.0.0",
                vapidPublicKey: "configured", aiEnabled: ai, analysisRevision: analysis, metadataRevision: 1,
                globalWatermarkID: 0, unreadCount: head, features: features, pushPreviewMode: mode)
    }

    static func code(_ value: String = "00-ABC", revision: Int64 = 1, expiry: Int64 = 0) -> Analysis {
        Analysis(otp: value, expiresAt: expiry, category: "", manual: false,
                 state: "pending", error: "", revision: revision)
    }

    static func message(_ id: Int64 = 1, sender: String = "DEMO", sim: String = "+12025550101",
                        timestamp: Int64 = time, history: Bool = false, direction: String = "in",
                        body: String = "Synthetic", analysis: Analysis = .unknown) -> Message {
        Message(id: id, deviceID: "source", receiver: sim, sender: sender, body: body, timestamp: timestamp,
                subscriptionID: 1, contact: "", historical: history, direction: direction, analysis: analysis)
    }
}

final class DomainTests: XCTestCase {
    func testOriginCredentialsAndCanonicalEncoding() throws {
        let origin = try HubOrigin("  HTTPS://HUB.example:443/ ")
        XCTAssertEqual(origin.value, "https://hub.example")
        XCTAssertEqual(try HubOrigin("https://[::1]:18473/").value, "https://[::1]:18473")
        for invalid in ["http://hub.example", "example.com", "https://a/b", "https://a?test",
                        "https://example.org/#", "https://user:pass@example.org", "https://a:",
                        "https://a:0", "https://b:65536", "https://host%2F", "https://a\\bad",
                        "https://foo\nbar", "https:///api", "http://localhost:8080"] {
            XCTAssertThrowsError(try HubOrigin(invalid), invalid)
        }
        let request = try origin.request(path: "/api/messages",
                                         parameters: ["sim": "+1", "q": "a+b &%2B"], token: "synthetic")
        XCTAssertEqual(request.url?.absoluteString, "https://hub.example/api/messages?q=a%2Bb%20%26%252B&sim=%2B1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), origin.value)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertFalse(request.httpShouldHandleCookies)
        let ws = try origin.request(path: "/api/ws", token: "synthetic", socket: true)
        XCTAssertEqual(ws.url?.absoluteString, "wss://hub.example/api/ws")
        XCTAssertEqual(ws.value(forHTTPHeaderField: "Origin"), origin.value)
    }

    func testStrictLoginAndReadBodies() throws {
        let password = "  合成 🔑  "
        let encoded = try JSONEncoder().encode(LoginBody(name: "Demo", password: password))
        let object = try JSONSerialization.jsonObject(with: encoded) as? [String: String]
        XCTAssertEqual(object, ["kind": "ios", "name": "Demo", "password": password])
        let target: Int64 = 9_007_199_254_740_993
        let read = ReadIntent(sender: "DEMO", messageID: target, expectedEpoch: 7)
        let data = try JSONEncoder().encode(read)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["sender", "message_id", "expected_epoch"])
        XCTAssertEqual(json["message_id"] as? Int64, target)
        var message = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(Sample.message(target))) as? [String: Any])
        message["future_field"] = true
        let decoded = try JSONDecoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: message))
        XCTAssertEqual(decoded.id, target)
        XCTAssertNil(decoded.scope)
    }

    func testCapabilityAndErrorBoundaries() throws {
        XCTAssertNoThrow(try Sample.info().validate(deviceID: "viewer"))
        XCTAssertThrowsError(try Sample.info().validate(deviceID: "other"))
        XCTAssertThrowsError(try Sample.info(features: []).validate(deviceID: "viewer"))
        XCTAssertFalse(Sample.info(features: ["ios_viewer"]).guardedReads)
        XCTAssertFalse(Sample.info(mode: nil).privateWebPush)
        XCTAssertFalse(Sample.info(mode: "detailed").privateWebPush)
        XCTAssertTrue(Sample.info().privateWebPush)
        XCTAssertEqual(HubError.response(status: 401, code: "", login: true), .invalidPassword)
        XCTAssertEqual(HubError.response(status: 401, code: ""), .unauthorized)
        XCTAssertEqual(HubError.response(status: 400, code: "invalid_device", login: true), .unsupportedViewer)
        XCTAssertEqual(HubError.response(status: 409, code: "read_state_changed"), .readReset)
        XCTAssertEqual(HubError.response(status: 503, code: "unknown"), .unavailable)
        XCTAssertEqual(HubError.response(status: 400, code: "unknown"), .invalidResponse)
        XCTAssertEqual(HubError.response(status: 302, code: ""), .redirect)
        XCTAssertTrue(HubError.response(status: 429, code: "").retryable)
    }

    func testNoContentLinks() throws {
        XCTAssertTrue(HubOrigin.acceptsInboxLink(try XCTUnwrap(URL(string: "hongshu://inbox"))))
        for value in ["hongshu://inbox?sender=A", "hongshu://inbox#code", "hongshu://inbox/read",
                      "https://inbox", "hongshu://other@inbox", "hongshu://copy"] {
            XCTAssertFalse(HubOrigin.acceptsInboxLink(try XCTUnwrap(URL(string: value))))
        }
    }

    func testFreshnessAndWatermarksAreIndependentOfCopyExpiry() throws {
        let now = Sample.time
        let reads = ReadSnapshot(revision: 0, head: 120, global: 100, senders: ["DEMO": 102])
        func eligible(_ row: Message, floor: Int64 = 0, pending: Int64 = 0) -> Bool {
            DeliveryPolicy.eligible(row, now: now, floor: floor, reads: reads, pending: ["DEMO": pending])
        }
        XCTAssertTrue(eligible(Sample.message(103)))
        XCTAssertFalse(eligible(Sample.message(100, sender: "OTHER")))
        XCTAssertFalse(eligible(Sample.message(102)))
        XCTAssertFalse(eligible(Sample.message(103), pending: 103))
        XCTAssertFalse(eligible(Sample.message(103), floor: 103))
        XCTAssertFalse(eligible(Sample.message(103, direction: "out")))
        XCTAssertFalse(eligible(Sample.message(103, history: true)))
        XCTAssertFalse(eligible(Sample.message(103, timestamp: now + 1)))
        XCTAssertFalse(eligible(Sample.message(103, timestamp: now - 600_000)))
        XCTAssertFalse(eligible(Sample.message(103, analysis: Sample.code(expiry: now))))
        XCTAssertFalse(eligible(Sample.message(121)))
        XCTAssertFalse(DeliveryPolicy.eligible(Sample.message(103), now: nil, floor: 0, reads: reads, pending: [:]))
        let old = Sample.message(103, timestamp: now - 800_000, analysis: Sample.code())
        XCTAssertEqual(try DeliveryPolicy.clipboardDuration(displayed: old, current: old, now: now), 60)
        let short = Sample.message(103, analysis: Sample.code(expiry: now + 5500))
        XCTAssertEqual(try DeliveryPolicy.clipboardDuration(displayed: short, current: short, now: now), 5.5)
        XCTAssertThrowsError(try DeliveryPolicy.clipboardDuration(displayed: short, current: short, now: now + 5500))
        for replacement in [Sample.message(103), Sample.message(104, analysis: Sample.code()),
                            Sample.message(103, analysis: Sample.code(revision: 2)),
                            Sample.message(103, direction: "out", analysis: Sample.code())] {
            XCTAssertThrowsError(try DeliveryPolicy.clipboardDuration(displayed: old, current: replacement, now: now))
        }
    }

    func testServerClockRejectsSlowSamplesAndClockChanges() throws {
        let start = Date(timeIntervalSince1970: 100)
        let clock = try XCTUnwrap(ServerClock(serverTime: Sample.time, started: start, ended: start.addingTimeInterval(1)))
        XCTAssertEqual(clock.current(at: start.addingTimeInterval(3)), Sample.time + 2500)
        XCTAssertNil(clock.current(at: start.addingTimeInterval(600)))
        XCTAssertNil(clock.current(at: start))
        XCTAssertNil(ServerClock(serverTime: Sample.time, started: start, ended: start.addingTimeInterval(6)))
    }
}
