import Foundation
import XCTest
@testable import Hongshu

private actor ScriptedHub: SyncTransport {
    var info: HubInfo
    var page: SyncPage?
    var readPages: [ReadPage]
    var analysisPage: AnalysisPage?
    var resetAnalysis = false
    private(set) var readsRequested: [[String: String]] = []
    private(set) var sent: [ReadIntent] = []
    private(set) var fetches: [Int64] = []

    init(_ info: HubInfo, page: SyncPage? = nil, reads: [ReadPage] = []) {
        self.info = info
        self.page = page
        readPages = reads
    }

    func me(token: String) -> HubInfo { info }
    func serverTime(token: String) -> Int64 { Sample.time }

    func reads(token: String, parameters: [String: String]) throws -> ReadPage {
        readsRequested.append(parameters)
        if !readPages.isEmpty { return readPages.removeFirst() }
        return ReadPage(items: [], globalWatermarkID: 0, revision: 0,
                        head: info.cursor, epoch: info.epoch, more: false, next: "")
    }

    func mark(token: String, intent: ReadIntent) throws -> ReadReceipt {
        sent.append(intent)
        return ReadReceipt(ok: true, globalWatermarkID: 0, unreadCount: 0)
    }

    func sync(token: String, after: Int64, limit: Int) throws -> SyncPage {
        fetches.append(after)
        guard let page else { throw HubError.unavailable }
        return page
    }

    func metadata(token: String, since: Int64) -> MetadataPage {
        MetadataPage(revision: 1, epoch: info.epoch, unchanged: false, devices: [], sims: [], contacts: [:])
    }

    func configureReset(_ page: AnalysisPage) {
        resetAnalysis = true
        analysisPage = page
    }

    func analysis(token: String, after: Int64) throws -> AnalysisPage {
        if resetAnalysis {
            resetAnalysis = false
            throw HubError.analysisReset
        }
        guard let analysisPage else { throw HubError.invalidResponse }
        return analysisPage
    }

    nonisolated func engine(_ cache: ReaderCache) -> SyncEngine {
        SyncEngine(hub: self, token: "synthetic", deviceID: "viewer", cache: cache)
    }
}

private func readPage(_ items: [(String, Int64)], head: Int64 = 103, revision: Int64 = 12,
                      more: Bool = false, epoch: Int64 = 7) -> ReadPage {
    ReadPage(items: items.map { ReadPage.Item(sender: $0.0, messageID: $0.1) }, globalWatermarkID: 0,
             revision: revision, head: head, epoch: epoch, more: more, next: more ? (items.last?.0 ?? "") : "")
}

final class SyncEngineTests: XCTestCase {
    func testFirstAndUnchangedSnapshotsPreserveWatermarksAcrossPages() async throws {
        try await withTemporaryCache { cache, _ in
            let hub = ScriptedHub(Sample.info(), reads: [
                readPage([("+A", 101)], more: true), readPage([("B", 103)]), readPage([])
            ])
            let engine = hub.engine(cache)
            let snapshot = try await engine.downloadReads(epoch: 7, previous: nil, background: false)
            let unchanged = try await engine.downloadReads(epoch: 7, previous: snapshot, background: false)
            XCTAssertEqual(unchanged, snapshot)
            XCTAssertEqual(snapshot.senders, ["+A": 101, "B": 103])
            let queries = await hub.readsRequested
            XCTAssertEqual(queries, [
                ["epoch": "7", "limit": "200"],
                ["epoch": "7", "after": "+A", "revision": "12", "head": "103", "limit": "200"],
                ["epoch": "7", "since": "12", "head": "103", "limit": "200"]
            ])
            let writes = await hub.sent
            XCTAssertTrue(writes.isEmpty)
        }
    }

    func testSnapshotChurnRestartsWithoutMixingPagesOrEchoing() async throws {
        try await withTemporaryCache { cache, _ in
            let info = Sample.info(head: 103)
            let initial = try await cache.admit(info, deviceID: "viewer")
            let hub = ScriptedHub(info, page: SyncPage(messages: [Sample.message(103)], cursor: 103,
                                                       more: false, epoch: 7),
                                  reads: [readPage([("A", 99)], more: true), readPage([("B", 101)], revision: 13),
                                          readPage([("C", 103)], revision: 14)])
            let result = try await hub.engine(cache).reconcile(initial, background: false)
            XCTAssertEqual(result.state.reads?.senders, ["C": 103])
            let writes = await hub.sent
            XCTAssertTrue(writes.isEmpty)
            XCTAssertNil(result.suggestion)
            let epochReset = ScriptedHub(info, reads: [readPage([("A", 99)], more: true), readPage([], epoch: 8)])
            do {
                _ = try await epochReset.engine(cache).downloadReads(epoch: 7, previous: nil, background: false)
                XCTFail("Mixed epoch accepted")
            } catch HubError.epochChanged {}
        }
    }

    func testScopedReadQueueDoesNotSendZeroOrEchoAndWaitsForConfirmation() async throws {
        try await withTemporaryCache { cache, _ in
            let info = Sample.info(head: 103)
            _ = try await cache.admit(info, deviceID: "viewer")
            for id: Int64 in [101, 103, 101] {
                try await cache.enqueue(ReadIntent(sender: "DEMO", messageID: id, expectedEpoch: 7))
            }
            do {
                try await cache.enqueue(ReadIntent(sender: "DEMO", messageID: 0, expectedEpoch: 7))
                XCTFail("Read with implicit boundary")
            } catch HubError.staleAction {}
            let fixture = [Sample.message(101, sim: "A"), Sample.message(102, sim: "B"), Sample.message(103, sim: "A")]
            let hub = ScriptedHub(info, page: SyncPage(messages: fixture, cursor: 103, more: false, epoch: 7),
                                  reads: [readPage([("DEMO", 101)])])
            let state = try await cache.state()
            let partial = try await hub.engine(cache).reconcile(state, background: false)
            let sent = await hub.sent
            XCTAssertEqual(sent, [ReadIntent(sender: "DEMO", messageID: 103, expectedEpoch: 7)])
            XCTAssertEqual(partial.state.point.pending, ["DEMO": 103])
            let unguarded = try await cache.admit(Sample.info(head: 103, features: ["ios_viewer"]), deviceID: "viewer")
            let old = ScriptedHub(unguarded.point.info, reads: [readPage([("DEMO", 103)], revision: 15)])
            let confirmed = try await old.engine(cache).reconcile(unguarded, background: false)
            let unsafeWrites = await old.sent
            XCTAssertTrue(unsafeWrites.isEmpty)
            XCTAssertTrue(confirmed.state.point.pending.isEmpty)
        }
    }

    func testLookupRequiresExactIdentityAndNeverCommitsATail() async throws {
        try await withTemporaryCache { cache, _ in
            let info = Sample.info(head: 104)
            _ = try await cache.admit(info, deviceID: "viewer")
            for rows in [[], [Sample.message(104)], [Sample.message(103, sender: "OTHER")]] {
                let hub = ScriptedHub(info, page: SyncPage(messages: rows, cursor: rows.last?.id ?? 102,
                                                           more: false, epoch: 7))
                let result = try await hub.engine(cache).lookup(id: 103, sender: "DEMO", epoch: 7)
                XCTAssertNil(result)
            }
            let state = try await cache.state()
            XCTAssertEqual(state.point.cursor, 0)
            XCTAssertNil(state.point.ticket)
        }
    }

    func testAnalysisResetPreservesSMSProgress() async throws {
        try await withTemporaryCache { cache, _ in
            let old = Sample.info(head: 1, analysis: 5)
            _ = try await cache.admit(old, deviceID: "viewer")
            let row = Sample.message(1, analysis: Sample.code(revision: 1))
            try await cache.commit(SyncPage(messages: [row], cursor: 1, more: false, epoch: 7),
                                   after: 0, epoch: 7, now: nil, background: false)
            try await cache.commit(AnalysisPage(items: [], cursor: 5, more: false, epoch: 7), after: 0, epoch: 7)
            let info = Sample.info(head: 1, analysis: 2)
            let admitted = try await cache.admit(info, deviceID: "viewer")
            let hub = ScriptedHub(info)
            let revised = AnalysisPage.Item(id: 1, analysis: Sample.code("", revision: 2))
            await hub.configureReset(AnalysisPage(items: [revised], cursor: 2, more: false, epoch: 7))
            let result = try await hub.engine(cache).reconcile(admitted, background: false)
            XCTAssertEqual(result.state.point.cursor, 1)
            XCTAssertEqual(result.state.point.analysisCursor, 2)
            let corrected = try await cache.cached(id: 1, epoch: 7)
            XCTAssertEqual(corrected?.analysis.otp, "")
        }
    }

    func testBackgroundSkipsBackfillAndDoesNotReplayTickets() async throws {
        try await withTemporaryCache { cache, _ in
            let info = Sample.info(head: 101)
            let login = try await cache.admit(info, deviceID: "viewer")
            let hub = ScriptedHub(info)
            let skipped = try await hub.engine(cache).reconcile(login, background: true)
            XCTAssertNil(skipped.notify)
            let fetches = await hub.fetches
            XCTAssertTrue(fetches.isEmpty)
            try await cache.commit(SyncPage(messages: [Sample.message(101)], cursor: 101, more: false, epoch: 7),
                                   after: 0, epoch: 7, now: Sample.time, background: false)
            let latest = Sample.info(head: 103)
            let admitted = try await cache.admit(latest, deviceID: "viewer")
            let foreground = ScriptedHub(latest, page: SyncPage(messages: [Sample.message(102), Sample.message(103)],
                                                                 cursor: 103, more: false, epoch: 7))
            let result = try await foreground.engine(cache).reconcile(admitted, background: true)
            XCTAssertEqual(result.notify?.messageID, 103)
            let again = try await foreground.engine(cache).reconcile(result.state, background: true)
            XCTAssertNil(again.notify)
            XCTAssertEqual(result.state.point.ticket, again.state.point.ticket)
            let other = ScriptedHub(latest, reads: [readPage([("DEMO", 103)])])
            let withdrawn = try await other.engine(cache).reconcile(again.state, background: true)
            XCTAssertNil(withdrawn.state.point.ticket)
            XCTAssertNil(withdrawn.notify)
        }
    }
}
