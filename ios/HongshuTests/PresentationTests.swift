import Foundation
import XCTest

@testable import Hongshu

private func sample(
    _ id: Int64, peer: String = "DEMO", line: String = "Home",
    outbound: Bool = false, code: String = "", expiry: Int64 = 0,
    timestamp: Int64 = 500, historical: Bool = false
) -> Message {
    let analysis = Analysis(
        otp: code, expiresAt: expiry, category: "", manual: false,
        state: "complete", error: "", revision: 20)
    return Message(
        id: id, deviceID: "phone-a", receiver: line, sender: peer, body: "Synthetic \(id) \(code)",
        timestamp: timestamp, subscriptionID: 2, contact: "", historical: historical,
        direction: outbound ? "out" : "in", analysis: analysis, unreadCount: 1)
}

private func page(
    _ items: [Message], next: String? = nil, head: Int64? = 500,
    epoch: Int64 = 1, cached: Bool = false
) -> ReaderPage {
    ReaderPage(messages: items, more: next != nil, nextCursor: next, head: head, epoch: epoch, cached: cached)
}

@MainActor
private final class PageFixture: ReaderPageSource {
    var showsAIResults = false
    var results: [Result<ReaderPage, HubError>] = []
    var calls: [(MessageQuery, String?)] = []
    var inspected: [(Int64, String)] = []
    var lookupResult: Message?
    var lookupError: Error?
    var pending: CheckedContinuation<ReaderPage, Never>?
    private var waiting: CheckedContinuation<Void, Never>?

    func waitUntilRequested() async {
        if pending == nil { await withCheckedContinuation { waiting = $0 } }
    }

    func conversations(_ query: MessageQuery, cursor: String?) async throws -> ReaderPage {
        calls.append((query, cursor))
        guard !results.isEmpty else { throw HubError.invalidResponse }
        return try results.removeFirst().get()
    }

    func messages(_ query: MessageQuery, before: Int64?) async throws -> ReaderPage {
        calls.append((query, before.map(String.init)))
        if query.q == "delayed" {
            return await withCheckedContinuation {
                pending = $0
                waiting?.resume()
                waiting = nil
            }
        }
        guard !results.isEmpty else { throw HubError.invalidResponse }
        return try results.removeFirst().get()
    }

    func lookup(id: Int64, sender: String) async throws -> Message? {
        inspected.append((id, sender))
        if let lookupError { throw lookupError }
        return lookupResult
    }
}

final class PresentationTests: XCTestCase {
    @MainActor
    func testListPresentationAndStaleResults() async {
        XCTAssertEqual(SenderAvatar.monogram(" 鸿枢", kind: .knownContact), "鸿")
        XCTAssertEqual(SenderAvatar.monogram("Alice Chen", kind: .knownContact), "AC")
        XCTAssertEqual(SenderAvatar.monogram("Alice", kind: .knownContact), "A")
        XCTAssertNil(SenderAvatar.monogram("123", kind: .knownContact))
        XCTAssertNil(SenderAvatar.monogram("ALIPAY", kind: .serviceID))
        XCTAssertNil(SenderAvatar.monogram("+8613800138001", kind: .phoneNumber))
        let now = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        XCTAssertEqual(ConversationTimestamp.label(yesterday, now: now), String(localized: "Yesterday"))
        let browser = BrowserState(.conversations)
        let store = PageFixture()
        let item = sample(10)
        store.results = [.success(page([item]))]
        await browser.rows.load(browser.scope, from: store)
        XCTAssertTrue(browser.canOpen(item))
        browser.scope.query.q = "new"
        browser.select(item)
        XCTAssertNil(browser.thread)
        XCTAssertFalse(browser.canOpen(item))
    }

    @MainActor
    func testTailUsesSMSOrderAndKeepsReadingPosition() async {
        let store = PageFixture()
        let thread = ThreadState(sender: "DEMO")
        let older = sample(10, timestamp: 100)
        let first = sample(30, timestamp: 200)
        let next = sample(20, timestamp: 300)
        store.results = [
            .success(page([first, older])),
            .success(page([next, first], next: "more")),
            .success(page([older])),
            .success(page([sample(80, timestamp: 400, historical: true), next, first, older])),
            .success(page([sample(81, timestamp: 400), next, first, older])),
        ]
        await thread.reload(from: store)
        XCTAssertNil(thread.insertedAtBottom)
        thread.anchor = older.id
        await thread.reload(from: store)
        XCTAssertEqual(thread.anchor, older.id)
        XCTAssertTrue(thread.rows.items.contains(older))
        XCTAssertTrue(thread.newMessages)
        thread.jumpToLatest()
        XCTAssertEqual(thread.anchor, next.id)
        XCTAssertFalse(thread.canJump)
        await thread.reload(from: store)
        XCTAssertNil(thread.insertedAtBottom)
        XCTAssertFalse(thread.newMessages)
        await thread.reload(from: store)
        XCTAssertEqual(thread.insertedAtBottom, 81)
        XCTAssertEqual(thread.anchor, 81)
    }

    @MainActor
    func testWindowBoundariesAndMotionPolicy() {
        for (accessibility, two, three) in [(false, 680, 910), (true, 920, 1200)] {
            func layout(_ width: Int, compact: Bool = false) -> ReaderLayout {
                ReaderLayout.resolve(width: CGFloat(width), compact: compact, accessibility: accessibility)
            }
            XCTAssertEqual(layout(two - 1), .compact)
            XCTAssertEqual(layout(two), .double)
            XCTAssertEqual(layout(three - 1), .double)
            XCTAssertEqual(layout(three), .triple)
            XCTAssertEqual(layout(three, compact: true), .compact)
        }
        for mode in DesignMotion.allCases {
            XCTAssertTrue(mode.disablesAnimations(systemReduced: true))
            XCTAssertEqual(mode.disablesAnimations(systemReduced: false), mode == .reduced)
        }
        let scene = ReaderScene(id: UUID())
        XCTAssertFalse(scene.hasDetail)
        scene.destination = .sources
        scene.selectedSource = "A"
        XCTAssertTrue(scene.hasDetail)
        XCTAssertNil(scene.visiblePeer)
        scene.destination = .conversations
        XCTAssertFalse(scene.hasDetail)
    }

    func testLayoutTracksWindowAndReadableWidth() {
        XCTAssertEqual(ReaderLayout.resolve(width: 1200, compact: true, accessibility: false), .compact)
        XCTAssertEqual(ReaderLayout.resolve(width: 600, compact: false, accessibility: false), .compact)
        XCTAssertEqual(ReaderLayout.resolve(width: 820, compact: false, accessibility: false), .double)
        XCTAssertEqual(ReaderLayout.resolve(width: 820, compact: false, accessibility: true), .compact)
        XCTAssertEqual(ReaderLayout.resolve(width: 1366, compact: false, accessibility: true), .triple)
    }

    func testLocalContactRequiresAnUnambiguousCompleteNumber() throws {
        let local = try XCTUnwrap(LocalNumber(name: "Display", number: "+86 (138) 0000-0000"))
        XCTAssertTrue(local.matches("13800000000"))
        XCTAssertTrue(local.matches("008613800000000"))
        XCTAssertFalse(local.matches("0000000"))
        XCTAssertFalse(local.matches("+4413800000000"))
        XCTAssertFalse(local.matches("8613800000000"))
        XCTAssertFalse(local.matches("13800000000 ext1"))
        XCTAssertNil(LocalNumber(name: "Example", number: "HELPDESK"))
        XCTAssertNil(LocalNumber(name: "Example", number: "12345"))
        let foreign = try XCTUnwrap(LocalNumber(name: "Example", number: "+1 (202) 555-0101"))
        XCTAssertTrue(foreign.matches("+12025550101"))
        XCTAssertFalse(foreign.matches("2025550101"))
    }

    func testCodePreviewNeverContainsRecognizedDigitsAndExpiryIsStrict() {
        let item = sample(101, code: "001-A2", expiry: 10_000)
        XCTAssertFalse(item.preview(hidden: false).contains(item.analysis.otp))
        XCTAssertFalse(item.preview(hidden: true).contains(item.body))
        XCTAssertTrue(item.codeAvailable(at: 9_999))
        XCTAssertFalse(item.codeAvailable(at: 10_000))
        XCTAssertFalse(sample(102, outbound: true, code: "001-A2").codeAvailable(at: 10))
        XCTAssertTrue(sample(103, code: "004").codeAvailable(at: 60_000_000))
        XCTAssertFalse(sample(104).codeAvailable(at: 5))
        XCTAssertEqual(sample(104).preview(hidden: false), sample(104).body)
    }

    func testExternalDestinationShowsTheActualHostAndRejectsUntrustedSchemes() throws {
        let web = try XCTUnwrap(URL(string: "https://origin.example:8443/path?site=other.example"))
        XCTAssertEqual(MessageLink(web)?.authority, "origin.example:8443")
        for raw in [
            "http://origin.example", "https://alias@other.example", "file:///local", "hongshu://inbox", "https://origin.example:0/",
        ] {
            XCTAssertNil(MessageLink(try XCTUnwrap(URL(string: raw))))
        }
    }

    func testPageWindowRejectsMixedHeadsEpochsAndCyclicCursors() throws {
        let scope = SearchScope()
        var initial = PageWindow()
        try initial.add(page([sample(103)], next: "opaque"), for: scope)
        for invalid in [
            page([sample(102, peer: "OTHER")], head: 501),
            page([sample(102, peer: "OTHER")], epoch: 2),
            page([sample(102, peer: "OTHER")], next: "opaque"),
            page([sample(103, peer: "OTHER")]),
            page([sample(102)]),
            page([], next: "more"),
            page([], cached: true),
        ] {
            var candidate = initial
            XCTAssertThrowsError(try candidate.add(invalid, for: scope))
        }
        XCTAssertEqual(initial.items.map(\.id), [103])
    }

    @MainActor
    func testCursorResetReplacesAllOldHeadsAndRestartsOnce() async {
        let store = PageFixture()
        store.results = [
            .success(page([sample(103)], next: "cursor")),
            .failure(.cursorReset),
            .success(page([sample(109)], head: 501)),
        ]
        let rows = PagedReader()
        let scope = SearchScope(query: MessageQuery(q: "Synthetic"))
        await rows.load(scope, from: store)
        await rows.load(scope, from: store, append: true)
        XCTAssertEqual(store.calls.map { $0.1 }, [nil, "cursor", nil])
        XCTAssertTrue(store.calls.allSatisfy { $0.0 == scope.query })
        XCTAssertEqual(rows.items.map(\.id), [109])
        XCTAssertFalse(rows.more)
        store.results = [.failure(.cursorReset), .failure(.cursorReset)]
        await rows.load(scope, from: store)
        XCTAssertNotNil(rows.error)
        XCTAssertEqual(store.calls.count, 5)
        XCTAssertEqual(rows.items.map(\.id), [109])
    }

    @MainActor
    func testLocalContactSearchScansAllHeadsButSendsNoSelectedFields() async throws {
        let contact = try XCTUnwrap(LocalNumber(name: "Selected", number: "13800000000"))
        let scope = SearchScope(
            query: MessageQuery(q: contact.name, sender: contact.phone),
            result: .messages, local: contact)
        let store = PageFixture()
        store.results = [
            .success(page([sample(303, peer: "0000000")], next: "page-2")),
            .success(page([sample(302, peer: "13800000000"), sample(301, peer: "+8613800000000")])),
        ]
        let browser = BrowserState(.conversations)
        browser.pick(contact)
        await browser.rows.load(scope, from: store)
        XCTAssertEqual(browser.rows.scanned, 3)
        XCTAssertEqual(browser.rows.items.map(\.id), [302, 301])
        XCTAssertEqual(store.calls.count, 2)
        XCTAssertTrue(store.calls.allSatisfy { $0.0.parameters.isEmpty })
        browser.select(try XCTUnwrap(browser.rows.items.last))
        XCTAssertEqual(browser.thread?.scope.query, MessageQuery(sender: "+8613800000000"))
        browser.clearContact()
        XCTAssertNil(browser.localNumber)
        XCTAssertNil(browser.scope.local)
        XCTAssertNil(browser.rows.displayed)
        XCTAssertTrue(browser.rows.items.isEmpty)
        XCTAssertNil(browser.thread)
    }

    @MainActor
    func testDelayedResponseCannotOverwriteNewSearch() async throws {
        let store = PageFixture()
        let rows = PagedReader()
        let delayed = SearchScope(query: MessageQuery(q: "delayed"), result: .messages)
        let newer = SearchScope(query: MessageQuery(q: "current"), result: .messages)
        store.results = [.success(page([sample(140)]))]
        let pending = Task { await rows.load(delayed, from: store) }
        await store.waitUntilRequested()
        let resume = try XCTUnwrap(store.pending)
        await rows.load(newer, from: store)
        resume.resume(returning: page([sample(101)]))
        _ = await pending.value
        XCTAssertEqual(rows.displayed, newer)
        XCTAssertEqual(rows.items.map(\.id), [140])
        XCTAssertNil(rows.error)
    }

    @MainActor
    func testDualSIMNeedsFullThreadAndDisplayedRecordBeforeRead() async {
        let store = PageFixture()
        store.results = [
            .success(page([sample(103), sample(101)])),
            .success(page([sample(103), sample(102, line: "Work"), sample(101)])),
        ]
        let thread = ThreadState(sender: "DEMO", filter: MessageQuery(sim: "Home", device: "phone-a"), focusID: 103)
        await thread.reload(from: store)
        XCTAssertNil(thread.readBoundary)
        thread.showFullThread()
        XCTAssertNil(thread.readBoundary)
        await thread.reload(from: store)
        XCTAssertEqual(thread.readBoundary?.id, 103)
        thread.anchor = 102
        XCTAssertEqual(thread.readBoundary?.id, 102)
        thread.anchor = 99
        XCTAssertNil(thread.readBoundary)
        thread.anchor = nil
        XCTAssertNil(thread.readBoundary)
    }

    @MainActor
    func testFullThreadKeepsVisibleOrIsolatedHomeHitAcrossNewerWorkMessages() async {
        let home = MessageQuery(sim: "Home", device: "phone-a")
        let work = [sample(103, line: "Work"), sample(102, line: "Work")]
        for (initialID, isolated) in [(101, false), (100, false), (101, true)] {
            let store = PageFixture()
            let thread = ThreadState(sender: "DEMO", filter: home, focusID: Int64(initialID))
            store.lookupResult = sample(101)
            store.results = [
                .success(page(isolated ? [] : [sample(101), sample(100)])),
                .success(page(isolated ? work : work + [sample(101), sample(100)])),
                .success(page(work + [sample(101)]))
            ]
            await thread.reload(from: store)
            XCTAssertEqual(thread.focusedMessage?.id ?? thread.anchor, Int64(initialID))
            if initialID == 100 { thread.anchor = 101 }
            thread.showFullThread()
            XCTAssertEqual(thread.focusID, 101)
            XCTAssertNil(thread.anchor)
            XCTAssertNil(thread.readBoundary)
            await thread.reload(from: store)
            XCTAssertEqual(store.calls.last?.0, MessageQuery(sender: "DEMO"))
            if isolated {
                XCTAssertEqual(thread.focusedMessage?.id, 101)
                XCTAssertNil(thread.readBoundary)
                XCTAssertEqual(store.inspected.map { $0.0 }, [101, 101])
                await thread.reload(from: store)
            }
            XCTAssertEqual(thread.anchor, 101)
            XCTAssertEqual(thread.readBoundary?.id, 101)
        }
    }

    @MainActor
    func testFullThreadResolvesUnavailableSelectionUnlessUserMovedOrChoseRecent() async {
        let homeCodes = MessageQuery(sim: "Home", device: "phone-a", group: "otp")
        let home102 = sample(102, line: "Home", code: "123456")
        let home100 = sample(100, line: "Home", code: "654321")
        let work103 = sample(103, line: "Work")
        let plain101 = sample(101, line: "Home")

        // 1. 101 only available in the full thread: pending focus resolves to 101, not fallback 102.
        do {
            let store = PageFixture()
            store.lookupResult = plain101
            store.results = [
                .success(page([home102, home100])),
                .success(page([work103, home102, plain101, home100]))
            ]
            let thread = ThreadState(sender: "DEMO", filter: homeCodes, focusID: 101)
            await thread.runQuery(revision: 1, retry: 0, active: true, from: store)
            XCTAssertTrue(thread.lookupFailed)
            XCTAssertEqual(thread.focusID, 101)
            XCTAssertEqual(thread.anchor, 102)
            XCTAssertNil(thread.readBoundary)

            thread.showFullThread()
            XCTAssertEqual(thread.focusID, 101)
            XCTAssertNil(thread.anchor)
            XCTAssertNil(thread.readBoundary)
            await thread.runQuery(revision: 1, retry: 0, active: true, from: store)
            XCTAssertFalse(thread.lookupFailed)
            XCTAssertEqual(thread.anchor, 101)
            XCTAssertEqual(thread.readBoundary?.id, 101)
        }

        // 2. 101 unavailable in both scopes: retries 101 in full thread and keeps reads disabled.
        do {
            let store = PageFixture()
            store.lookupResult = plain101
            store.results = [
                .success(page([home102, home100])),
                .success(page([work103, home102, home100]))
            ]
            let thread = ThreadState(sender: "DEMO", filter: homeCodes, focusID: 101)
            await thread.runQuery(revision: 1, retry: 0, active: true, from: store)
            XCTAssertTrue(thread.lookupFailed)
            XCTAssertEqual(thread.anchor, 102)
            XCTAssertNil(thread.readBoundary)

            store.lookupResult = nil
            thread.showFullThread()
            XCTAssertEqual(thread.focusID, 101)
            await thread.runQuery(revision: 1, retry: 0, active: true, from: store)
            XCTAssertEqual(store.inspected.map(\.0), [101, 101])
            XCTAssertTrue(thread.lookupFailed)
            XCTAssertEqual(thread.anchor, 103)
            XCTAssertNil(thread.readBoundary)
        }

        // 3. Deliberate scroll control: moving off the fallback selects the scrolled row (100).
        do {
            let store = PageFixture()
            store.lookupResult = plain101
            store.results = [
                .success(page([home102, home100])),
                .success(page([work103, home102, plain101, home100]))
            ]
            let thread = ThreadState(sender: "DEMO", filter: homeCodes, focusID: 101)
            await thread.runQuery(revision: 1, retry: 0, active: true, from: store)
            XCTAssertTrue(thread.lookupFailed)
            thread.anchor = 100

            thread.showFullThread()
            XCTAssertEqual(thread.focusID, 100)
            await thread.runQuery(revision: 1, retry: 0, active: true, from: store)
            XCTAssertFalse(thread.lookupFailed)
            XCTAssertEqual(thread.anchor, 100)
            XCTAssertEqual(thread.readBoundary?.id, 100)
        }

        // 4. Show recent messages control: explicitly abandoning 101 keeps fallback 102.
        do {
            let store = PageFixture()
            store.lookupResult = plain101
            store.results = [
                .success(page([home102, home100])),
                .success(page([work103, home102, plain101, home100]))
            ]
            let thread = ThreadState(sender: "DEMO", filter: homeCodes, focusID: 101)
            await thread.runQuery(revision: 1, retry: 0, active: true, from: store)
            XCTAssertTrue(thread.lookupFailed)
            thread.showRecent()
            XCTAssertFalse(thread.lookupFailed)
            XCTAssertNil(thread.focusID)
            XCTAssertEqual(thread.anchor, 102)

            thread.showFullThread()
            XCTAssertEqual(thread.focusID, 102)
            await thread.runQuery(revision: 1, retry: 0, active: true, from: store)
            XCTAssertFalse(thread.lookupFailed)
            XCTAssertEqual(thread.anchor, 102)
            XCTAssertEqual(thread.readBoundary?.id, 102)
        }
    }

    @MainActor
    func testOffPageErrorsRetainHitAndRetrySameRevisionUntilCommitted() async {
        let store = PageFixture()
        let hit = sample(1)
        let thread = ThreadState(sender: "DEMO", focusID: hit.id)
        let original = (11...60).reversed().map { sample(Int64($0)) }
        let next = [sample(61)] + original.dropLast()
        store.lookupResult = hit
        store.results = [
            .success(page(original, next: "more")),
            .success(page(next, next: "more")),
            .failure(.offline),
            .success(page(next, next: "more")),
            .success(page(next, next: "more")),
            .success(page(next, next: "more"))
        ]
        await thread.runQuery(revision: 1, retry: 0, active: true, from: store)
        let failures: [(Error?, String?)] = [
            (HubError.invalidResponse, HubError.invalidResponse.localizedDescription),
            (nil, HubError.offline.localizedDescription), // Page failure, lookup never starts.
            (CancellationError(), nil)
        ]
        for (lookupError, banner) in failures {
            store.lookupError = lookupError
            await thread.runQuery(revision: 2, retry: 0, active: true, from: store)
            XCTAssertEqual(thread.rows.items, original)
            XCTAssertNil(thread.anchor)
            XCTAssertFalse(thread.lookupFailed)
            XCTAssertNil(thread.readBoundary)
            XCTAssertEqual(ThreadPrimaryState.resolve(thread: thread, locked: false),
                           .focusedHit(hit, bannerError: banner))
            XCTAssertEqual(ThreadPrimaryState.resolve(thread: thread, locked: true), .locked)
        }
        store.lookupError = nil
        for _ in 0..<2 { await thread.runQuery(revision: 2, retry: 0, active: true, from: store) }
        XCTAssertEqual(store.calls.count, 5)
        XCTAssertEqual(thread.rows.items, next)
        XCTAssertEqual(thread.focusedMessage, hit)
        XCTAssertNil(thread.rows.error)
        store.lookupResult = nil
        await thread.runQuery(revision: 3, retry: 0, active: true, from: store)
        XCTAssertTrue(thread.lookupFailed)
        XCTAssertNil(thread.focusedMessage)
        XCTAssertNil(thread.readBoundary)
    }

    @MainActor
    func testFailedRevisionDuringPullIsConsumedOnceAndCanBeRetried() async {
        let browser = BrowserState(.conversations)
        let thread = ThreadState(sender: "DEMO")
        for isThread in [false, true] {
            let store = PageFixture()
            store.results = [.failure(.offline), .failure(.offline), .success(page([sample(100)]))]
            var revision = 1
            func query(retry: Int) async {
                if isThread {
                    await thread.runQuery(revision: revision, retry: retry, active: true, from: store)
                } else {
                    await browser.runQuery(revision: revision, retry: retry, active: true, from: store)
                }
            }
            func pull(_ refresh: () async -> Void) async {
                if isThread {
                    await thread.pullToRefresh(refreshHub: refresh, currentRevision: { revision }, retry: 0, from: store)
                } else {
                    await browser.pullToRefresh(refreshHub: refresh, currentRevision: { revision }, retry: 0, from: store)
                }
            }
            let rows = isThread ? thread.rows : browser.rows
            await pull {
                revision = 2
                await query(retry: 0)
                XCTAssertNotNil(rows.error)
            }
            XCTAssertEqual(store.calls.count, 1)
            XCTAssertNotNil(rows.error)
            await pull {}
            XCTAssertEqual(store.calls.count, 2)
            await query(retry: 1)
            XCTAssertEqual(store.calls.count, 3)
            XCTAssertNil(rows.error)
            XCTAssertEqual(rows.items.first?.id, 100)
        }
    }

    @MainActor
    func testOldSearchHitUsesOneLookupAndKeepsScrollWhenNewSMSArrives() async {
        let store = PageFixture()
        store.lookupResult = sample(2)
        store.results = [
            .success(page([sample(140), sample(139)])),
            .success(page([sample(141), sample(140), sample(139)])),
        ]
        let thread = ThreadState(sender: "DEMO", focusID: 2)
        await thread.reload(from: store)
        XCTAssertEqual(store.inspected.map { $0.0 }, [2])
        XCTAssertEqual(thread.focusedMessage?.id, 2)
        thread.anchor = 139
        await thread.reload(from: store)
        XCTAssertEqual(thread.anchor, 139)
        XCTAssertEqual(thread.readBoundary?.id, 139)
        XCTAssertTrue(thread.newMessages)
        XCTAssertTrue(thread.canJump)
    }

    @MainActor
    func testEvictedSelectionFallsBackToLoadedContextAndCanJump() async {
        let store = PageFixture()
        store.lookupResult = sample(42)
        store.results = [
            .success(page([sample(43), sample(42)])),
            .success(page([sample(200), sample(199)]))
        ]
        let thread = ThreadState(sender: "DEMO", focusID: 42)
        await thread.reload(from: store)
        XCTAssertEqual(thread.anchor, 42)
        await thread.reload(from: store)
        XCTAssertTrue(store.inspected.isEmpty)
        XCTAssertEqual(thread.readBoundary?.id, 199)
        XCTAssertTrue(thread.newMessages)
        XCTAssertTrue(thread.canJump)
        thread.jumpToLatest()
        XCTAssertEqual(thread.anchor, 200)
        XCTAssertFalse(thread.newMessages)
    }

    @MainActor
    func testLookupCannotEscapeLineCategoryOrPeer() async {
        let store = PageFixture()
        let filter = MessageQuery(sim: "Home", device: "phone-a", group: "otp")
        let thread = ThreadState(sender: "DEMO", filter: filter, focusID: 101)
        for invalid in [
            sample(102, code: "001"),
            sample(101, peer: "OTHER", code: "001"),
            sample(101, line: "Work", code: "001"),
            sample(101),
        ] {
            store.results = [.success(page([]))]
            store.lookupResult = invalid
            await thread.reload(from: store)
            XCTAssertNil(thread.focusedMessage)
            XCTAssertTrue(thread.lookupFailed)
            XCTAssertNil(thread.readBoundary)
        }
        store.results = [.success(page([]))]
        store.lookupResult = sample(101, code: "001")
        await thread.reload(from: store)
        XCTAssertEqual(thread.focusedMessage?.id, 101)
        XCTAssertFalse(thread.lookupFailed)
        thread.showRecent()
        XCTAssertNil(thread.focusedMessage)
        XCTAssertNil(thread.focusID)
    }

    @MainActor
    func testReturningToSameInboxKeepsLoadedResultsAndClearsModalState() async {
        let scene = ReaderScene(id: UUID())
        let store = PageFixture()
        store.results = [.success(page([sample(140)]))]
        await scene.inbox.rows.load(scene.inbox.scope, from: store)
        scene.inbox.senderDraft = "draft"
        scene.inbox.select(sample(140))
        scene.showInbox()
        XCTAssertNil(scene.inbox.senderDraft)
        XCTAssertNil(scene.inbox.thread)
        XCTAssertEqual(scene.inbox.rows.items.map(\.id), [140])
        scene.showSource("phone-a", line: "Home")
        store.results = [.success(page([sample(101)]))]
        await scene.inbox.rows.load(scene.inbox.scope, from: store)
        scene.showSource("phone-a", line: "Home")
        XCTAssertEqual(scene.inbox.rows.items.map(\.id), [101])
    }

    @MainActor
    func testTwoWindowsKeepIndependentDestinationFilterAndThread() {
        let left = ReaderScene(id: UUID())
        let right = ReaderScene(id: UUID())
        left.showSource("phone-a", line: "Home")
        left.inbox.thread = ThreadState(sender: "DEMO", filter: left.inbox.scope.query, focusID: 101)
        left.inbox.anchor = 101
        right.destination = .codes
        right.codes.thread = ThreadState(sender: "OTHER", filter: right.codes.scope.query)
        XCTAssertEqual(left.visiblePeer, "DEMO")
        XCTAssertEqual(right.visiblePeer, "OTHER")
        let second = ReaderScene(id: UUID())
        second.open(sender: "DEMO", messageID: 101, filter: left.inbox.scope.query)
        XCTAssertEqual(second.inbox.thread?.scope.query.sim, "Home")
        XCTAssertEqual(second.inbox.thread?.scope.query.device, "phone-a")
        XCTAssertNil(second.inbox.thread?.readBoundary)
        XCTAssertEqual(left.inbox.scope.query.sim, "Home")
        XCTAssertEqual(left.inbox.anchor, 101)
        XCTAssertTrue(right.inbox.scope.query.sim.isEmpty)
        XCTAssertEqual(right.codes.scope.query.group, "otp")
        XCTAssertFalse(right.codes.thread?.fullThread ?? true)
        right.showInbox()
        XCTAssertNil(right.visiblePeer)
        XCTAssertEqual(left.visiblePeer, "DEMO")
    }

    @MainActor
    func testCompactNavigationPreservesScopeAndThreadAcrossLayoutChanges() {
        let scene = ReaderScene(id: UUID())
        XCTAssertEqual(scene.compactPath, [])
        scene.inbox.scope.query.q = "demo"
        scene.inbox.anchor = 91
        scene.navigate(to: .codes)
        let thread = ThreadState(sender: "DEMO", filter: scene.codes.scope.query)
        scene.codes.thread = thread
        thread.anchor = 44
        XCTAssertEqual(scene.compactPath, [.codes, .codeThread])
        scene.pop(to: scene.compactPath)
        XCTAssertTrue(scene.codes.thread === thread)
        XCTAssertEqual(scene.codes.thread?.anchor, 44)
        scene.pop(to: [.codes])
        XCTAssertNil(scene.codes.thread)
        scene.pop(to: [])
        XCTAssertEqual(scene.destination, .conversations)
        XCTAssertEqual(scene.inbox.scope.query.q, "demo")
        XCTAssertEqual(scene.inbox.anchor, 91)
        scene.settingsPresented = true
        XCTAssertEqual(scene.compactPath, [.settings])
        scene.pop(to: [])
        XCTAssertFalse(scene.settingsPresented)
        XCTAssertEqual(scene.inbox.anchor, 91)
    }

    @MainActor
    func testSourceDetailAndCodeCategoryRemainDistinctFromCodesShortcut() {
        let scene = ReaderScene(id: UUID())
        scene.navigate(to: .sources)
        scene.selectedSource = "phone-a"
        XCTAssertEqual(scene.compactPath, [.sources, .sourceDetail])
        scene.showSource("phone-a", line: "Home")
        XCTAssertTrue(scene.compactPath.isEmpty)
        scene.inbox.chooseGroup(.otp)
        scene.open(sender: "DEMO", messageID: 101, filter: scene.inbox.scope.query)
        XCTAssertEqual(scene.compactPath, [.inboxThread])
        XCTAssertEqual(scene.inbox.thread?.filter, MessageQuery(sim: "Home", device: "phone-a", group: "otp"))
        scene.settingsPresented = true
        XCTAssertNil(scene.visiblePeer)
        scene.pop(to: [.inboxThread])
        XCTAssertEqual(scene.visiblePeer, "DEMO")
    }

    @MainActor
    func testFilterCompositionAndClearPreserveSearchAndResultType() {
        let browser = BrowserState(.conversations)
        browser.scope.query.q = "demo"
        browser.scope.result = .messages
        browser.chooseGroup(.personal)
        browser.chooseSource("phone-a", line: "Home")
        browser.senderDraft = "cancelled"
        browser.senderDraft = nil
        XCTAssertEqual(browser.scope.query.sender, "")
        browser.senderDraft = " DEMO "
        browser.applySender()
        XCTAssertEqual(browser.scope.query, MessageQuery(q: "demo", sim: "Home", device: "phone-a", sender: "DEMO", group: "personal"))
        browser.chooseSource("phone-b")
        XCTAssertEqual(browser.scope.query.sim, "")
        browser.chooseSource("phone-b", line: "Home")
        XCTAssertEqual(browser.scope.query.device, "phone-b")
        browser.clearFilters()
        XCTAssertEqual(browser.scope.query, MessageQuery(q: "demo"))
        XCTAssertEqual(browser.scope.result, .messages)
        XCTAssertFalse(browser.hasFilters)
        let codes = BrowserState(.codes)
        codes.chooseGroup(.all)
        codes.chooseSource("phone-a")
        codes.clearFilters()
        XCTAssertEqual(codes.scope, BrowserState.initial(.codes))
        XCTAssertFalse(codes.hasFilters)
    }

    func testOnlyOnlineInboxUsesGlobalUnread() {
        let inbox = ReaderDestination.conversations
        XCTAssertEqual(inbox.unreadBadge(online: true, globalUnread: 4), 4)
        XCTAssertNil(inbox.unreadBadge(online: true, globalUnread: nil))
        XCTAssertNil(inbox.unreadBadge(online: false, globalUnread: 4))
        XCTAssertNil(inbox.unreadBadge(online: true, globalUnread: 0))
        XCTAssertNil(ReaderDestination.codes.unreadBadge(online: true, globalUnread: 4))
        XCTAssertNil(ReaderDestination.sources.unreadBadge(online: true, globalUnread: 4))
    }

    @MainActor
    func testCapabilityChangeDropsOnlyUnsupportedCategoryWhileInboxIsHidden() {
        let scene = ReaderScene(id: UUID())
        let inbox = scene.inbox
        let query = MessageQuery(q: "demo", sim: "Home", device: "phone-a", sender: "DEMO")
        inbox.scope.query = query
        inbox.chooseGroup(.personal)
        inbox.thread = ThreadState(sender: "DEMO", filter: inbox.scope.query)
        inbox.senderDraft = "draft"
        inbox.anchor = 42
        scene.navigate(to: .sources)
        inbox.reconcileCategory(aiEnabled: true)
        XCTAssertNotNil(inbox.thread)
        XCTAssertFalse(inbox.categoryRemoved)
        inbox.reconcileCategory(aiEnabled: false)
        XCTAssertEqual(scene.destination, .sources)
        XCTAssertEqual(inbox.scope.query, query)
        XCTAssertTrue(inbox.categoryRemoved)
        XCTAssertNil(inbox.senderDraft)
        XCTAssertNil(inbox.thread)
        XCTAssertNil(inbox.anchor)
        inbox.chooseGroup(.other)
        XCTAssertFalse(inbox.categoryRemoved)
        inbox.reconcileCategory(aiEnabled: true)
        XCTAssertEqual(inbox.scope.query, query)
        XCTAssertTrue(inbox.categoryRemoved)
        scene.codes.removeUnavailableCategory()
        XCTAssertEqual(scene.codes.scope.query.group, "otp")
    }

    @MainActor
    func testTotalsExcludeGroupAndLocalContactAndInvalidateOnScopeOrIdentityChange() throws {
        let browser = BrowserState(.conversations)
        let identity = UUID()
        let first = try XCTUnwrap(browser.countRequest(identity: identity, revision: 1, online: true))
        browser.chooseGroup(.otp)
        XCTAssertEqual(first, browser.countRequest(identity: identity, revision: 1, online: true))
        XCTAssertNotEqual(first, browser.countRequest(identity: UUID(), revision: 1, online: true))
        XCTAssertNotEqual(first, browser.countRequest(identity: identity, revision: 2, online: true))
        browser.chooseSource("phone-a")
        XCTAssertNotEqual(first, browser.countRequest(identity: identity, revision: 1, online: true))
        XCTAssertNil(browser.countRequest(identity: identity, revision: 1, online: false))
        browser.pick(try XCTUnwrap(LocalNumber(name: "Demo", number: "12345678901")))
        XCTAssertNil(browser.countRequest(identity: identity, revision: 1, online: true))
    }

    @MainActor
    func testCompactMenuCountsExposeExactLocalizedMessageTotalsOnce() throws {
        for language in ["en", "zh-Hans"] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: language, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: url))
            let title = String(localized: "Codes", bundle: bundle)
            for count: Int64 in [0, 123_455, 123_456] {
                let expected = language == "en"
                    ? "\(title), messages: \(count.formatted())"
                    : "\(title)，\(count.formatted()) 条短信"
                XCTAssertEqual(BrowserState.menuAccessibilityLabel(title, count: count, bundle: bundle), expected)
            }
        }
    }

    @MainActor
    func testShortMenuLabelsBadgesAndSourceFormatting() {
        // Distinct SF Symbols and single-line menu labels without "Total messages" prose.
        let standard = MessageGroup.allowed(ai: false)
        XCTAssertEqual(Set(standard.map(\.menuSymbol)).count, standard.count)
        for group in MessageGroup.allowed(ai: true) {
            XCTAssertFalse(group.menuTitle.contains("\n"))
            XCTAssertFalse(group.menuTitle.contains("Total"))
            XCTAssertFalse(group.menuTitle.contains("总数"))
        }

        let browser = BrowserState(.conversations)
        let id = UUID()
        let req = browser.countRequest(identity: id, revision: 3, online: true)
        browser.totalsKey = req
        browser.totals = ["all": 9, "otp": 0, "other": 9]

        // Zero is explicitly returned so .badge(Text(...)) displays "0".
        XCTAssertEqual(browser.menuBadgeCount(for: .all, identity: id, revision: 3, online: true), 9)
        XCTAssertEqual(browser.menuBadgeCount(for: .otp, identity: id, revision: 3, online: true), 0)
        XCTAssertEqual(BrowserState.formatMenuCount(0), 0.formatted())
        XCTAssertFalse(BrowserState.formatMenuCount(125_000).isEmpty)

        // Missing key, offline, stale revision, different identity, or inactive destination hide the badge.
        XCTAssertNil(browser.menuBadgeCount(for: .personal, identity: id, revision: 3, online: true))
        XCTAssertNil(browser.menuBadgeCount(for: .all, identity: id, revision: 3, online: false))
        XCTAssertNil(browser.menuBadgeCount(for: .all, identity: id, revision: 4, online: true))
        XCTAssertNil(browser.menuBadgeCount(for: .all, identity: UUID(), revision: 3, online: true))
        XCTAssertNil(browser.menuBadgeCount(for: .all, identity: id, revision: 3, online: true, activeDestination: false))

        // Historical unregistered SIM never borrows a current card's label.
        let devices = [Device(id: "phone-a", name: "Pixel 9", kind: "android", admin: false, upload: true,
                              notify: false, revoked: false, createdAt: 1)]
        let sims = [
            SIM(deviceID: "phone-a", phone: "+8613800138001", label: "CMCC Main", subscriptionID: 1),
            SIM(deviceID: "phone-a", phone: "+8613800138002", label: "Unicom Backup", subscriptionID: 2)
        ]
        let registered = sample(1, line: "+8613800138001")
        let former = sample(2, line: "+8613900009988")
        let sources = SourceFormatting(devices: devices, sims: sims, allLoaded: [registered, former])
        XCTAssertEqual(sources.rowPrefix(for: registered), "CMCC Main")
        let historical = sources.rowPrefix(for: former)
        XCTAssertNotNil(historical)
        XCTAssertTrue(historical?.contains("9988") == true)
        XCTAssertFalse(historical?.contains("CMCC") == true)
        let pinned = SourceFormatting(devices: devices, sims: sims, allLoaded: [registered],
                                      activeFilter: MessageQuery(sim: "+8613800138001", device: "phone-a"))
        XCTAssertNil(pinned.rowPrefix(for: registered))
    }

    @MainActor
    func testCodeCopyControllerCancellationAndReuseFencesEffects() async {
        let controller = CodeCopyController()
        var announcements: [String] = []
        var task: Task<Void, Never>?
        // Resume only once the operation is suspended inside the copy request.
        @MainActor
        func startCopy() async -> CheckedContinuation<Void, Error> {
            await withCheckedContinuation { ready in
                task = controller.perform(
                    operation: {
                        try await withCheckedThrowingContinuation { ready.resume(returning: $0) }
                    },
                    announce: {
                        XCTAssertTrue(controller.copied)
                        announcements.append($0)
                    },
                    holdDuration: .zero
                )
            }
        }

        let first = await startCopy()
        XCTAssertTrue(controller.copying)
        controller.reset()
        first.resume()
        await task?.value
        XCTAssertFalse(controller.copying)
        XCTAssertFalse(controller.copied)
        XCTAssertEqual(controller.successTrigger, 0)
        XCTAssertEqual(controller.failureTrigger, 0)
        XCTAssertTrue(announcements.isEmpty)

        let stale = await startCopy()
        let staleTask = task
        controller.reset()
        let fresh = await startCopy()
        stale.resume(throwing: HubError.offline)
        await staleTask?.value
        XCTAssertTrue(controller.copying, "Stale error must not clear the active replacement request")
        XCTAssertNil(controller.failure)
        XCTAssertEqual(controller.failureTrigger, 0)

        fresh.resume()
        await task?.value
        XCTAssertFalse(controller.copying)
        XCTAssertFalse(controller.copied)
        XCTAssertEqual(controller.successTrigger, 1)
        XCTAssertEqual(announcements, [String(localized: "Copied")])
    }

    @MainActor
    func testExpiryDeadlineFollowsPageAndFocusWithoutRevisionChange() async {
        let scene = ReaderScene(id: UUID())
        scene.now = 10_000
        let store = PageFixture()
        let thread = ThreadState(sender: "DEMO", focusID: 1)
        scene.inbox.thread = thread
        func clock() -> ExpiryClockKey {
            ExpiryClockKey(scene: scene, active: true, revision: 1, suggestion: nil)
        }
        let empty = clock()
        XCTAssertNil(empty.deadline)
        store.results = [.success(page([sample(2, code: "123", expiry: 14_000)])), .success(page([]))]
        await scene.codes.rows.load(scene.codes.scope, from: store)
        let pageClock = clock()
        XCTAssertNotEqual(pageClock, empty)
        XCTAssertEqual(pageClock.deadline, 14_000)
        store.lookupResult = sample(1, code: "456", expiry: 11_000)
        await thread.reload(from: store)
        XCTAssertNotEqual(clock(), pageClock)
        XCTAssertEqual(clock().deadline, 11_000)
        XCTAssertEqual(scene.nextCodeExpiry(after: scene.now, suggestion: sample(3, code: "789", expiry: 10_001)), 10_001)
        scene.now = 11_000
        XCTAssertEqual(clock(), pageClock)
        scene.now = 14_000
        XCTAssertEqual(clock(), empty)
    }

    @MainActor
    func testCopyReplacementDuringSuspensionHoldAndFailure() async {
        let controller = CodeCopyController()
        let old = sample(1, code: "123")
        var corrected = old
        corrected.analysis = sample(1, code: "456").analysis
        var task: Task<Void, Never>?
        let suspended: CheckedContinuation<Void, Never> = await withCheckedContinuation { ready in
            task = controller.perform(operation: {
                await withCheckedContinuation { ready.resume(returning: $0) }
            }, announce: { _ in XCTFail("Stale announcement") })
        }
        XCTAssertTrue(controller.resetIfChanged(from: old, to: corrected))
        suspended.resume()
        await task?.value
        XCTAssertFalse(controller.copying)
        XCTAssertEqual(controller.successTrigger, 0)

        await withCheckedContinuation { ready in
            task = controller.perform(operation: {}, announce: { _ in ready.resume() }, holdDuration: .seconds(60))
        }
        XCTAssertTrue(controller.copied)
        var renamed = corrected
        renamed.contact = "Synthetic contact"
        XCTAssertFalse(controller.resetIfChanged(from: corrected, to: renamed))
        XCTAssertTrue(controller.copied)
        XCTAssertTrue(controller.resetIfChanged(from: corrected, to: old))
        XCTAssertFalse(controller.copied)
        await task?.value

        await controller.perform(operation: { throw HubError.offline })?.value
        XCTAssertNotNil(controller.failure)
        XCTAssertTrue(controller.resetIfChanged(from: old, to: corrected))
        XCTAssertNil(controller.failure)
        XCTAssertTrue(controller.resetIfChanged(from: corrected, to: sample(1, code: "456")), "Body-only edit")
    }

    @MainActor
    func testDirectCopyCancellationBeforeStartAndDuringHoldAllowsRetry() async throws {
        let controller = CodeCopyController()
        let early = try XCTUnwrap(controller.perform(operation: { XCTFail("Cancelled before execution") }))
        early.cancel()
        await early.value
        XCTAssertFalse(controller.copying)
        XCTAssertFalse(controller.copied)
        var hold: Task<Void, Never>?
        await withCheckedContinuation { ready in
            hold = controller.perform(operation: {}, announce: { _ in ready.resume() }, holdDuration: .seconds(60))
        }
        XCTAssertTrue(controller.copied)
        hold?.cancel()
        await hold?.value
        XCTAssertFalse(controller.copying)
        XCTAssertFalse(controller.copied)
        XCTAssertNil(controller.failure)
        let retry = try XCTUnwrap(controller.perform(operation: {}, announce: { _ in }, holdDuration: .zero))
        await retry.value
        XCTAssertEqual(controller.successTrigger, 2)
    }
}
