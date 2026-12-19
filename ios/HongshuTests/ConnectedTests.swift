#if DEBUG && targetEnvironment(simulator)
import Foundation
import XCTest
@testable import Hongshu

final class ConnectedTests: XCTestCase {
    private struct Fixture: Decodable {
        let port: UInt16
        let password: String
    }

    private struct Hint: Decodable {
        let type: String
        let cursor: Int64
    }

    // CI also checks for a post-logout 401 observed by this fixture. A skipped
    // test, a closed socket or a single warm-up frame cannot satisfy the gate.
    @MainActor
    func testViewerRoundTrip() async throws {
        guard let url = Bundle(for: ConnectedTests.self).url(forResource: "Loopback", withExtension: "json") else {
            throw XCTSkip("Use bash ios/ci.sh to start a disposable Hub")
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let hub = try HubClient(origin: HubOrigin("http://127.0.0.1:\(fixture.port)"))
        defer { hub.cancel() }
        try await hub.testConnection()
        let login = try await hub.login(name: "Connected Test", password: fixture.password)
        XCTAssertTrue(login.device.isViewer)
        let me = try await hub.me(token: login.token)
        try me.validate(deviceID: login.device.id)
        XCTAssertTrue(me.guardedReads)
        XCTAssertEqual(me.cursor, 103)
        XCTAssertEqual(me.pushPreviewMode, "generic")

        let socket = try hub.socket(token: login.token)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        for expected in [me.cursor, me.cursor + 1] {
            guard case .string(let frame) = try await socket.receive() else {
                return XCTFail("Expected a text change hint")
            }
            let hint = try JSONDecoder().decode(Hint.self, from: Data(frame.utf8))
            XCTAssertEqual(hint.type, "changed")
            XCTAssertEqual(hint.cursor, expected)
        }
        let delta = try await hub.sync(token: login.token, after: me.cursor, limit: 50)
        try delta.validate(after: me.cursor, epoch: me.epoch)
        XCTAssertEqual(delta.messages.map(\.id), [104])

        let query = MessageQuery(sim: "+12025550102", device: "phone-a", sender: "DEMO")
        let filtered = try await hub.conversations(token: login.token, query: query, cursor: nil)
        XCTAssertEqual(filtered.messages.map(\.id), [102])
        XCTAssertEqual(filtered.messages.first?.unreadCount, 3)
        let history = try await hub.messages(token: login.token, query: query, before: nil)
        XCTAssertEqual(history.epoch, me.epoch)
        XCTAssertEqual(history.messages.map(\.id), [102])
        let metadata = try await hub.metadata(token: login.token, since: 0)
        XCTAssertEqual(metadata.sims?.count, 2)
        let old = ReadIntent(sender: "DEMO", messageID: 103, expectedEpoch: me.epoch - 1)
        do {
            _ = try await hub.mark(token: login.token, intent: old)
            XCTFail("Expected an epoch precondition failure")
        } catch HubError.epochChanged {}
        let mark = ReadIntent(sender: "DEMO", messageID: 103, expectedEpoch: me.epoch)
        let result = try await hub.mark(token: login.token, intent: mark)
        XCTAssertEqual(result.unreadCount, 1)
        let reads = try await hub.reads(token: login.token, parameters: ["epoch": String(me.epoch)])
        XCTAssertEqual(reads.items.first?.messageID, 103)

        try await hub.logout(token: login.token)
        do {
            _ = try await hub.me(token: login.token)
            XCTFail("Revoked viewer still active")
        } catch HubError.unauthorized {}
    }
}
#endif
