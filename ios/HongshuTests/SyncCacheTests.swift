import Foundation
import XCTest
@testable import Hongshu

func withTemporaryCache(_ work: (ReaderCache, URL) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("test.sqlite")
    let cache = ReaderCache(file: file)
    _ = try await cache.open(deviceID: "viewer")
    try await work(cache, file)
    await cache.close()
}

final class SyncCacheTests: XCTestCase {
    func testAtomicPageRollbackAndRestoredEpoch() async throws {
        try await withTemporaryCache { cache, file in
            _ = try await cache.admit(Sample.info(head: 3), deviceID: "viewer")
            let rows = [Sample.message(1), Sample.message(3, analysis: Sample.code())]
            try await cache.saveReads(ReadSnapshot(revision: 1, head: 3, global: 0, senders: [:]), epoch: 7)
            let first = SyncPage(messages: rows, cursor: 3, more: false, epoch: 7)
            let candidate = try await cache.commit(first, after: 0, epoch: 7, now: Sample.time, background: true)
            XCTAssertNil(candidate)
            let invalid = [
                SyncPage(messages: [Sample.message(4)], cursor: 5, more: false, epoch: 7),
                SyncPage(messages: [], cursor: 3, more: true, epoch: 7),
                SyncPage(messages: [Sample.message(4), Sample.message(4)], cursor: 4, more: false, epoch: 7),
                SyncPage(messages: [Sample.message(4)], cursor: 4, more: false, epoch: 8)
            ]
            for page in invalid {
                do {
                    try await cache.commit(page, after: 3, epoch: 7, now: Sample.time, background: false)
                    XCTFail("Invalid page committed")
                } catch is HubError {}
            }
            let db = try SQLiteStore(url: file)
            try db.execute("""
                CREATE TRIGGER no_room BEFORE INSERT ON state
                BEGIN SELECT RAISE(ABORT, 'simulated disk failure'); END;
                """)
            do {
                let next = SyncPage(messages: [Sample.message(5)], cursor: 5, more: false, epoch: 7)
                try await cache.commit(next, after: 3, epoch: 7, now: Sample.time, background: false)
                XCTFail("Checkpoint write must fail")
            } catch HubError.storage {}
            try db.execute("DROP TRIGGER no_room")
            let rolledBack = try await cache.state()
            XCTAssertEqual(rolledBack.point.cursor, 3)
            XCTAssertEqual(rolledBack.count, 2)
            for id: Int64 in [1, 3, 1] {
                try await cache.enqueue(ReadIntent(sender: "DEMO", messageID: id, expectedEpoch: 7))
            }
            await cache.close()
            let reopened = try await cache.open(deviceID: "viewer")
            XCTAssertEqual(reopened?.point.pending, ["DEMO": 3])
            let newer = try await cache.admit(Sample.info(epoch: 8, head: 5), deviceID: "viewer")
            XCTAssertEqual(newer.count, 0)
            XCTAssertNil(newer.reads)
            XCTAssertEqual(newer.point.cursor, 0)
            XCTAssertEqual(newer.point.floor, 5)
            XCTAssertTrue(newer.point.pending.isEmpty)
            do {
                try await cache.enqueue(ReadIntent(sender: "DEMO", messageID: 3, expectedEpoch: 7))
                XCTFail("Stale epoch")
            } catch HubError.epochChanged {}
        }
    }

    func testAnalysisCorrectionsAndHistoryNeverRealert() async throws {
        try await withTemporaryCache { cache, _ in
            _ = try await cache.admit(Sample.info(), deviceID: "viewer")
            let snapshot = ReadSnapshot(revision: 0, head: 3, global: 0, senders: [:])
            try await cache.saveReads(snapshot, epoch: 7)
            let row = Sample.message(3, analysis: Sample.code())
            let page = SyncPage(messages: [row], cursor: 3, more: false, epoch: 7)
            try await cache.commit(page, after: 0, epoch: 7, now: Sample.time, background: true)
            let original = try await cache.state()
            XCTAssertEqual(original.point.ticket?.messageID, 3)
            let analysis = AnalysisPage(items: [.init(id: 3, analysis: Sample.code("", revision: 2))],
                                        cursor: 2, more: false, epoch: 7)
            try await cache.commit(analysis, after: 0, epoch: 7)
            let changed = try await cache.cached(id: 3, epoch: 7)
            XCTAssertEqual(changed?.analysis.otp, "")
            let after = try await cache.state()
            XCTAssertEqual(after.point.ticket, original.point.ticket)
            XCTAssertEqual(after.point.analysisCursor, 2)
            XCTAssertEqual(after.point.cursor, 3)
            try await cache.enqueue(ReadIntent(sender: "DEMO", messageID: 3, expectedEpoch: 7))
            let withdrawn = try await cache.finish(epoch: 7, now: Sample.time, complete: true)
            XCTAssertNil(withdrawn.point.ticket)
            let flipped = try await cache.admit(Sample.info(head: 3, ai: true), deviceID: "viewer")
            XCTAssertEqual(flipped.count, 0)
            XCTAssertEqual(flipped.point.floor, 3)
        }
    }

    func testCacheEvictionAndExactSIMFiltering() async throws {
        try await withTemporaryCache { cache, _ in
            _ = try await cache.admit(Sample.info(), deviceID: "viewer")
            let rows = (1...503).map { Sample.message(Int64($0), sim: $0.isMultiple(of: 2) ? "B" : "A") }
            let page = SyncPage(messages: rows, cursor: 503, more: false, epoch: 7)
            try await cache.commit(page, after: 0, epoch: 7, now: nil, background: false)
            let result = try await cache.state()
            XCTAssertEqual(result.count, 500)
            let heads = try await cache.offline(query: MessageQuery(sim: "B"), epoch: 7,
                                                conversations: true, before: nil)
            XCTAssertEqual(heads.messages.map(\.id), [502])
            XCTAssertEqual(heads.messages.first?.unreadCount, 500)
            XCTAssertTrue(heads.cached)
            let body = String(repeating: "x", count: 64_000)
            let large = (504...803).map { Sample.message(Int64($0), body: body) }
            try await cache.commit(SyncPage(messages: large, cursor: 803, more: false, epoch: 7),
                                   after: 503, epoch: 7, now: nil, background: false)
            let bounded = try await cache.state()
            XCTAssertLessThan(bounded.count, 263)
            XCTAssertEqual(bounded.point.cursor, 803)
            try await cache.clearCache(epoch: 7)
            let cleared = try await cache.state()
            XCTAssertEqual(cleared.count, 0)
            XCTAssertEqual(cleared.point.cursor, 803)
        }
    }
}
