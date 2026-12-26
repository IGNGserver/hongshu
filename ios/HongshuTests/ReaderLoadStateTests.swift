import Foundation
import XCTest

@testable import Hongshu

@MainActor
private final class ManualReaderClock: ReaderClock {
    private struct Sleeper {
        let id: UUID
        let deadline: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private(set) var nowMilliseconds = 0
    private var sleepers: [Sleeper] = []

    nonisolated func sleep(milliseconds: Int) async throws {
        guard milliseconds > 0 else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                Task { @MainActor in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let target = self.nowMilliseconds + milliseconds
                    self.sleepers.append(Sleeper(id: id, deadline: target, continuation: continuation))
                    self.sleepers.sort { $0.deadline < $1.deadline }
                }
            }
        } onCancel: {
            Task { @MainActor in
                if let index = self.sleepers.firstIndex(where: { $0.id == id }) {
                    let cancelled = self.sleepers.remove(at: index)
                    cancelled.continuation.resume(throwing: CancellationError())
                }
            }
        }
    }

    func advance(to targetMilliseconds: Int) async {
        await settle()
        precondition(targetMilliseconds >= nowMilliseconds)
        while let next = sleepers.first, next.deadline <= targetMilliseconds {
            sleepers.removeFirst()
            nowMilliseconds = next.deadline
            next.continuation.resume()
            await settle()
        }
        nowMilliseconds = targetMilliseconds
        await settle()
    }

    func settle() async {
        for _ in 0..<8 {
            await Task.yield()
        }
    }
}

@MainActor
private final class SuspendingPageSource: ReaderPageSource {
    var showsAIResults = false
    var calls: [(kind: String, query: MessageQuery, cursor: String?)] = []
    private var pendingPages: [(key: String, continuation: CheckedContinuation<Result<ReaderPage, HubError>, Never>)] = []
    private var pendingLookups: [CheckedContinuation<Message?, Never>] = []

    func conversations(_ query: MessageQuery, cursor: String?) async throws -> ReaderPage {
        calls.append(("conversations", query, cursor))
        let result = await withCheckedContinuation { continuation in
            pendingPages.append((query.q, continuation))
        }
        return try result.get()
    }

    func messages(_ query: MessageQuery, before: Int64?) async throws -> ReaderPage {
        calls.append(("messages", query, before.map(String.init)))
        let result = await withCheckedContinuation { continuation in
            pendingPages.append((query.q, continuation))
        }
        return try result.get()
    }

    func lookup(id: Int64, sender: String) async throws -> Message? {
        calls.append(("lookup", MessageQuery(sender: sender), String(id)))
        return await withCheckedContinuation { continuation in
            pendingLookups.append(continuation)
        }
    }

    var pendingPageCount: Int { pendingPages.count }
    var pendingLookupCount: Int { pendingLookups.count }

    func resolveNextPage(_ result: Result<ReaderPage, HubError>) async {
        guard !pendingPages.isEmpty else {
            XCTFail("Expected a pending page request")
            return
        }
        let entry = pendingPages.removeFirst()
        entry.continuation.resume(returning: result)
        for _ in 0..<8 { await Task.yield() }
    }

    func resolvePage(matching q: String, with result: Result<ReaderPage, HubError>) async {
        guard let index = pendingPages.firstIndex(where: { $0.key == q }) else {
            XCTFail("Missing pending request for query '\(q)'")
            return
        }
        let entry = pendingPages.remove(at: index)
        entry.continuation.resume(returning: result)
        for _ in 0..<8 { await Task.yield() }
    }

    func resolveNextLookup(_ message: Message?) async {
        guard !pendingLookups.isEmpty else {
            XCTFail("Expected a pending lookup")
            return
        }
        let continuation = pendingLookups.removeFirst()
        continuation.resume(returning: message)
        for _ in 0..<8 { await Task.yield() }
    }
}

private func loadItem(_ id: Int64, sender: String = "DEMO", timestamp: Int64 = 1_000) -> Message {
    Message(
        id: id,
        deviceID: "phone-a",
        receiver: "+12025550101",
        sender: sender,
        body: "Synthetic \(id)",
        timestamp: timestamp,
        subscriptionID: 1,
        contact: "",
        historical: false,
        direction: "in",
        analysis: .unknown,
        unreadCount: 1
    )
}

private func loadPage(_ items: [Message], next: String? = nil, head: Int64? = 500) -> ReaderPage {
    ReaderPage(messages: items, more: next != nil, nextCursor: next, head: head, epoch: 7, cached: false)
}

final class ReaderLoadStateTests: XCTestCase {
    @MainActor
    func testIndicatorDelayBoundariesAndFastCompletionWithoutFlash() async {
        let clock = ManualReaderClock()
        let source = SuspendingPageSource()
        let browser = BrowserState(.conversations)

        // Fast 80 ms initial response never shows the delayed indicator.
        let fast = Task {
            await browser.runQuery(revision: 1, retry: 0, active: true, from: source, clock: clock)
        }
        await clock.settle()
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .initialLoading(showIndicator: false, scanned: nil)
        )
        await clock.advance(to: 80)
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .initialLoading(showIndicator: false, scanned: nil)
        )
        await source.resolveNextPage(.success(loadPage([loadItem(101)])))
        await fast.value
        XCTAssertFalse(browser.indicatorVisible)
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .content(refreshing: false, appending: false, bannerError: nil, appendError: nil)
        )

        // Slow 800 ms filter switch stays quiet at 149 ms, activates at 150 ms, and settles at 800 ms.
        let slowClock = ManualReaderClock()
        browser.chooseGroup(.other)
        let slow = Task {
            await browser.runQuery(revision: 1, retry: 0, active: true, from: source, clock: slowClock)
        }
        await slowClock.settle()
        XCTAssertFalse(browser.canOpen(loadItem(101)))
        await slowClock.advance(to: 149)
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .updatingStale(showIndicator: false, scanned: nil)
        )
        await slowClock.advance(to: 150)
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .updatingStale(showIndicator: true, scanned: nil)
        )
        await slowClock.advance(to: 800)
        await source.resolveNextPage(.success(loadPage([loadItem(102)])))
        await slow.value
        XCTAssertFalse(browser.indicatorVisible)
        XCTAssertFalse(browser.rows.loading)
        XCTAssertEqual(browser.rows.items.map(\.id), [102])
    }

    @MainActor
    func testEmptyToSearchDebounceNeverOverlapsEmptyAndLoadingAndSupportsCancel() async {
        let clock = ManualReaderClock()
        let source = SuspendingPageSource()
        let browser = BrowserState(.conversations)

        // Settle an initial empty page first.
        let first = Task {
            await browser.runQuery(revision: 1, retry: 0, active: true, from: source, clock: clock)
        }
        await clock.settle()
        await source.resolveNextPage(.success(loadPage([])))
        await first.value
        XCTAssertEqual(BrowserPrimaryState.resolve(browser: browser, locked: false), .empty(.noConversations))

        // Immediately start typing a search: at 0, 149, 150, and 300 ms it must NEVER show .empty!
        browser.scope.query.q = "alpha"
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .initialLoading(showIndicator: false, scanned: nil)
        )
        let searchTask = Task {
            await browser.runQuery(revision: 1, retry: 0, active: true, from: source, clock: clock)
        }
        await clock.settle()
        XCTAssertEqual(source.calls.count, 1, "Search must still be debouncing before 300 ms")

        await clock.advance(to: 149)
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .initialLoading(showIndicator: false, scanned: nil)
        )
        await clock.advance(to: 150)
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .initialLoading(showIndicator: true, scanned: nil)
        )
        XCTAssertEqual(source.calls.count, 1, "150 ms indicator must not wait for or trigger early network I/O")

        // Cancel during debounce back to "" at 220 ms: zero extra network calls, returns directly to settled empty.
        await clock.advance(to: 220)
        searchTask.cancel()
        browser.scope.query.q = ""
        await searchTask.value
        XCTAssertEqual(source.calls.count, 1)
        XCTAssertFalse(browser.indicatorVisible)
        XCTAssertEqual(BrowserPrimaryState.resolve(browser: browser, locked: false), .empty(.noConversations))

        // Now run a full 300 ms debounced search through 3000 ms completion.
        let fullClock = ManualReaderClock()
        browser.scope.query.q = "beta"
        let committed = Task {
            await browser.runQuery(revision: 1, retry: 0, active: true, from: source, clock: fullClock)
        }
        await fullClock.advance(to: 300)
        XCTAssertEqual(source.calls.count, 2)
        await fullClock.advance(to: 3000)
        await source.resolveNextPage(.success(loadPage([loadItem(205)])))
        await committed.value
        XCTAssertFalse(browser.indicatorVisible)
        XCTAssertEqual(browser.rows.items.map(\.id), [205])
    }

    @MainActor
    func testOutOfOrderQueriesErrorClearingAppendInterruptionAndPullToRefreshCoalescing() async {
        let clock = ManualReaderClock()
        let source = SuspendingPageSource()
        let browser = BrowserState(.conversations)

        // Query A fails, then user switches to scope B: A's error must clear immediately.
        browser.scope.query.q = "slowA"
        let failA = Task {
            await browser.runQuery(revision: 1, retry: 0, active: true, from: source, clock: clock)
        }
        await clock.advance(to: 300)
        await source.resolvePage(matching: "slowA", with: .failure(.offline))
        await failA.value
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .failure(message: HubError.offline.localizedDescription)
        )

        // Switch to query A2 (slow) then B (fast): A2's old error is gone immediately, and B wins.
        let raceClock = ManualReaderClock()
        browser.scope.query.q = "raceA"
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .initialLoading(showIndicator: false, scanned: nil)
        )
        let taskA = Task {
            await browser.runQuery(revision: 1, retry: 0, active: true, from: source, clock: raceClock)
        }
        await raceClock.advance(to: 300)
        XCTAssertEqual(source.pendingPageCount, 1)

        taskA.cancel()
        browser.scope.query.q = "raceB"
        let taskB = Task {
            await browser.runQuery(revision: 1, retry: 0, active: true, from: source, clock: raceClock)
        }
        await raceClock.advance(to: 600)
        XCTAssertEqual(source.pendingPageCount, 2)

        await source.resolvePage(matching: "raceB", with: .success(loadPage([loadItem(301)], next: "p2")))
        await taskB.value
        await source.resolvePage(matching: "raceA", with: .success(loadPage([loadItem(999)])))
        await taskA.value
        XCTAssertEqual(browser.rows.displayed?.query.q, "raceB")
        XCTAssertEqual(browser.rows.items.map(\.id), [301])

        // Start appending page 2, then interrupt with a pull-to-refresh on the same revision.
        let appendTask = Task {
            await browser.rows.load(browser.scope, from: source, append: true)
        }
        await clock.settle()
        XCTAssertEqual(
            BrowserPrimaryState.resolve(browser: browser, locked: false),
            .content(refreshing: false, appending: true, bannerError: nil, appendError: nil)
        )

        var currentRevision = 1
        let callsBeforeRefresh = source.calls.count
        let pullSameRev = Task {
            await browser.pullToRefresh(
                refreshHub: {},
                currentRevision: { currentRevision },
                retry: 0,
                from: source,
                clock: clock
            )
        }
        await clock.settle()
        // Resolve the interrupted append first, then the refresh page.
        await source.resolveNextPage(.success(loadPage([loadItem(300)], head: 500)))
        await source.resolveNextPage(.success(loadPage([loadItem(302)], head: 501)))
        _ = await appendTask.value
        await pullSameRev.value
        XCTAssertEqual(source.calls.count - callsBeforeRefresh, 1, "Same-revision pull-to-refresh reloads once")
        XCTAssertEqual(browser.rows.items.map(\.id), [302])

        // Pull-to-refresh that advances revision coalesces with concurrent runQuery for that new revision.
        let callsBeforeAdvance = source.calls.count
        let pullAdvancing = Task {
            await browser.pullToRefresh(
                refreshHub: { currentRevision = 2 },
                currentRevision: { currentRevision },
                retry: 0,
                from: source,
                clock: clock
            )
        }
        await clock.settle()
        let concurrentTask = Task {
            await browser.runQuery(revision: 2, retry: 0, active: true, from: source, clock: clock)
        }
        await clock.settle()
        XCTAssertEqual(source.calls.count - callsBeforeAdvance, 1, "Concurrent task & refresh share one load")
        await source.resolveNextPage(.success(loadPage([loadItem(303)], head: 502)))
        await pullAdvancing.value
        await concurrentTask.value
        XCTAssertFalse(browser.rows.loading)
        XCTAssertEqual(browser.rows.items.map(\.id), [303])
    }

    @MainActor
    func testDelayedFocusLookupMetadataAndWindowDeactivation() async {
        let clock = ManualReaderClock()
        let source = SuspendingPageSource()
        let thread = ThreadState(sender: "DEMO", focusID: 42)

        let loadThread = Task {
            await thread.runQuery(revision: 1, retry: 0, active: true, from: source, clock: clock)
        }
        await clock.advance(to: 150)
        XCTAssertEqual(
            ThreadPrimaryState.resolve(thread: thread, locked: false),
            .initialLoading(showIndicator: true)
        )

        // Latest page arrives WITHOUT message 42; thread must stay in initialLoading until lookup finishes!
        await source.resolveNextPage(.success(loadPage([loadItem(140), loadItem(139)])))
        XCTAssertTrue(thread.resolvingFocus)
        XCTAssertNil(thread.anchor, "Must not scroll to the latest tail while waiting for off-page focus lookup")
        XCTAssertEqual(
            ThreadPrimaryState.resolve(thread: thread, locked: false),
            .initialLoading(showIndicator: true)
        )

        await source.resolveNextLookup(loadItem(42))
        await loadThread.value
        XCTAssertFalse(thread.resolvingFocus)
        XCTAssertFalse(thread.indicatorVisible)
        XCTAssertEqual(ThreadPrimaryState.resolve(thread: thread, locked: false), .focusedHit(loadItem(42)))

        // Window deactivation cancels any pending work cleanly without residual busy flags.
        await thread.runQuery(revision: 2, retry: 0, active: false, from: source, clock: clock)
        XCTAssertFalse(thread.rows.loading)
        XCTAssertFalse(thread.indicatorVisible)

        // Metadata unknown vs offline vs empty vs loaded, and uncached offline root state.
        XCTAssertEqual(
            SourceDirectoryState.resolve(hasMetadata: false, deviceCount: 0, online: true, syncing: true, failure: nil, delayElapsed: false),
            .loading(showIndicator: false)
        )
        XCTAssertEqual(
            SourceDirectoryState.resolve(hasMetadata: false, deviceCount: 0, online: true, syncing: true, failure: nil, delayElapsed: true),
            .loading(showIndicator: true)
        )
        XCTAssertEqual(
            SourceDirectoryState.resolve(hasMetadata: false, deviceCount: 0, online: false, syncing: false, failure: "Offline", delayElapsed: true),
            .failure(message: "Offline")
        )
        XCTAssertEqual(
            SourceDirectoryState.resolve(hasMetadata: true, deviceCount: 0, online: true, syncing: false, failure: nil, delayElapsed: true),
            .empty
        )
        XCTAssertEqual(
            SourceDirectoryState.resolve(hasMetadata: true, deviceCount: 2, online: true, syncing: true, failure: nil, delayElapsed: true),
            .loaded
        )
        XCTAssertEqual(
            RootWindowState.resolve(locked: false, ready: false, hasSession: true, failure: "Offline", delayElapsed: true),
            .startupFailure(message: "Offline")
        )
        XCTAssertEqual(
            RootWindowState.resolve(locked: false, ready: false, hasSession: false, failure: nil, delayElapsed: false),
            .restoring(showIndicator: false)
        )
    }

    @MainActor
    func testRefreshChecksLivePositionAtOrBeyondPriorDepthAndFetchesOnlyOneExtraPage() async {
        let clock = ManualReaderClock()
        func messages(_ range: ClosedRange<Int>) -> [Message] {
            range.reversed().map { loadItem(Int64($0)) }
        }
        for (depth, newest, scrollDuringLoad) in [(49, 51, false), (50, 60, true), (50, 60, false), (49, 110, false)] {
            let source = SuspendingPageSource()
            let thread = ThreadState(sender: "DEMO")
            let initial = Task { await thread.reload(from: source, clock: clock) }
            await clock.settle()
            await source.resolveNextPage(.success(loadPage(messages(1...depth), next: depth == 50 ? "more" : nil)))
            _ = await initial.value
            if !scrollDuringLoad { thread.anchor = 1 }
            let refresh = Task { await thread.reload(from: source, clock: clock) }
            await clock.settle()
            if scrollDuringLoad {
                XCTAssertEqual(thread.anchor, 50)
                thread.anchor = 1
            }
            let oldest = newest - 49
            await source.resolveNextPage(.success(loadPage(messages(oldest...newest), next: "more")))
            XCTAssertEqual(source.pendingPageCount, 1)
            XCTAssertEqual(source.calls.last?.cursor, String(oldest))
            if source.pendingPageCount > 0 {
                let more = newest > 100
                await source.resolveNextPage(.success(loadPage(messages(max(1, oldest - 50)...(oldest - 1)),
                                                               next: more ? "more" : nil)))
            }
            if source.pendingPageCount > 0 { await source.resolveNextPage(.failure(.invalidResponse)) }
            _ = await refresh.value
            XCTAssertEqual(source.calls.count, 3)
            XCTAssertEqual(thread.anchor, newest > 100 ? 11 : 1)
            XCTAssertEqual(thread.readBoundary?.id, thread.anchor)
            XCTAssertTrue(thread.newMessages)
        }
    }

    @MainActor
    func testSameKeyRestartKeepsReplacementCategoryRecoveryAndThreadCompletion() async {
        let clock = ManualReaderClock()
        let browser = BrowserState(.conversations)
        browser.chooseGroup(.personal)
        let thread = ThreadState(sender: "DEMO")
        for isThread in [false, true] {
            let source = SuspendingPageSource()
            func query() -> Task<Void, Never> {
                Task {
                    if isThread {
                        await thread.runQuery(revision: 1, retry: 0, active: true, from: source, clock: clock)
                    } else {
                        await browser.runQuery(revision: 1, retry: 0, active: true, from: source, clock: clock)
                    }
                }
            }
            let old = query()
            await clock.settle()
            if isThread {
                thread.cancelLoading()
            } else {
                browser.chooseGroup(.all)
                browser.chooseGroup(.personal)
            }
            let replacement = query()
            await clock.settle()
            XCTAssertEqual(source.pendingPageCount, 2)
            await source.resolveNextPage(.success(loadPage([loadItem(5)])))
            await old.value
            let joining = query()
            await clock.settle()
            XCTAssertEqual(source.calls.count, 2, "The replacement must still accept same-key waiters")
            await source.resolveNextPage(isThread ? .success(loadPage([loadItem(6)])) : .failure(.aiDisabled))
            if source.pendingPageCount > 0 { await source.resolveNextPage(.failure(.invalidResponse)) }
            await replacement.value
            await joining.value
            if isThread {
                let repeatQuery = query()
                await clock.settle()
                if source.pendingPageCount > 0 { await source.resolveNextPage(.failure(.invalidResponse)) }
                await repeatQuery.value
                XCTAssertEqual(source.calls.count, 2)
                XCTAssertEqual(thread.readBoundary?.id, 6)
            } else {
                XCTAssertTrue(browser.categoryRemoved)
                XCTAssertEqual(browser.scope.query.group, "")
                XCTAssertNil(browser.rows.error)
            }
        }
    }

    @MainActor
    func testResolvedSelectionRollingOffPageKeepsVisibleAnchorAndArrival() async {
        let clock = ManualReaderClock()
        let source = SuspendingPageSource()
        let thread = ThreadState(sender: "DEMO", focusID: 1)
        let initial = Task { await thread.reload(from: source, clock: clock) }
        await clock.settle()
        let first = (1...50).reversed().map { loadItem(Int64($0)) }
        await source.resolveNextPage(.success(loadPage(first, next: "more")))
        _ = await initial.value
        XCTAssertEqual(thread.anchor, 1)
        thread.anchor = 30

        let next = [loadItem(51)] + Array(first.dropLast())
        let refresh = Task { await thread.reload(from: source, clock: clock) }
        await clock.settle()
        await source.resolveNextPage(.success(loadPage(next, next: "more")))
        XCTAssertEqual(source.pendingLookupCount, 0)
        if source.pendingLookupCount > 0 { await source.resolveNextLookup(loadItem(1)) }
        _ = await refresh.value
        XCTAssertEqual(thread.rows.items, next)
        XCTAssertEqual(thread.anchor, 30)
        XCTAssertEqual(thread.readBoundary?.id, 30)
        XCTAssertTrue(thread.newMessages)
        XCTAssertTrue(thread.canJump)
        XCTAssertEqual(
            ThreadPrimaryState.resolve(thread: thread, locked: false),
            .messages(refreshing: false, loadingEarlier: false, bannerError: nil, earlierError: nil)
        )
        thread.jumpToLatest()
        XCTAssertEqual(thread.anchor, 51)
        XCTAssertFalse(thread.newMessages)
        XCTAssertFalse(thread.canJump)
    }

    @MainActor
    func testPendingFocusRetainsWindowAcrossEmptyAndSupersededLookups() async {
        let clock = ManualReaderClock()
        let source = SuspendingPageSource()
        let thread = ThreadState(sender: "DEMO", focusID: 42)
        let original = [loadItem(50), loadItem(30)]
        func load(_ revision: Int) -> Task<Void, Never> {
            Task {
                await thread.runQuery(revision: revision, retry: 0, active: true, from: source, clock: clock)
            }
        }
        let initial = load(1)
        await clock.settle()
        await source.resolveNextPage(.success(loadPage(original)))
        await source.resolveNextLookup(nil)
        await initial.value
        XCTAssertTrue(thread.lookupFailed)
        XCTAssertEqual(thread.anchor, 50)

        let empty = load(2)
        await clock.settle()
        await source.resolveNextPage(.success(loadPage([])))
        XCTAssertTrue(thread.resolvingFocus)
        XCTAssertFalse(thread.initialFocusLoad)
        XCTAssertEqual(thread.rows.items, original)
        await clock.advance(to: 149)
        XCTAssertEqual(
            ThreadPrimaryState.resolve(thread: thread, locked: false),
            .updatingStale(showIndicator: false)
        )
        await clock.advance(to: 150)
        XCTAssertEqual(
            ThreadPrimaryState.resolve(thread: thread, locked: false),
            .updatingStale(showIndicator: true)
        )

        let next = [loadItem(51)] + original
        let interrupted = load(3)
        await clock.settle()
        await source.resolveNextPage(.success(loadPage(next)))
        await source.resolveNextLookup(loadItem(42))
        await empty.value
        XCTAssertEqual(thread.rows.items, original)
        let latest = load(4)
        await clock.settle()
        await source.resolveNextPage(.success(loadPage(next)))
        thread.anchor = 30
        await source.resolveNextLookup(loadItem(42))
        await interrupted.value
        XCTAssertEqual(thread.rows.items, original)
        await source.resolveNextLookup(loadItem(42))
        await latest.value
        XCTAssertFalse(thread.resolvingFocus)
        XCTAssertFalse(thread.indicatorVisible)
        XCTAssertEqual(thread.rows.items, next)
        XCTAssertEqual(thread.anchor, 30)
        XCTAssertEqual(thread.readBoundary?.id, 30)
        XCTAssertTrue(thread.newMessages)
        XCTAssertTrue(thread.canJump)
        XCTAssertEqual(
            ThreadPrimaryState.resolve(thread: thread, locked: false),
            .messages(refreshing: false, loadingEarlier: false, bannerError: nil, earlierError: nil)
        )
        thread.showRecent()
        XCTAssertEqual(thread.anchor, 51)
        XCTAssertFalse(thread.newMessages)
        XCTAssertFalse(thread.canJump)
    }

    @MainActor
    func testDebouncedSearchObserverDoesNotRetryFailedPull() async {
        let clock = ManualReaderClock()
        let source = SuspendingPageSource()
        let browser = BrowserState(.conversations)
        var revision = 1

        // 1. Display the inbox at revision 1.
        let initial = Task {
            await browser.runQuery(revision: revision, retry: 0, active: true, from: source, clock: clock)
        }
        await clock.settle()
        await source.resolveNextPage(.success(loadPage([loadItem(101)])))
        await initial.value
        XCTAssertEqual(browser.rows.items.map(\.id), [101])
        XCTAssertEqual(source.calls.count, 1)

        // 2. Fail a search for "demo" so the previous inbox remains visible.
        browser.scope.query.q = "demo"
        let failedSearch = Task {
            await browser.runQuery(revision: revision, retry: 0, active: true, from: source, clock: clock)
        }
        await clock.advance(to: 300)
        await source.resolveNextPage(.failure(.offline))
        await failedSearch.value
        XCTAssertEqual(browser.rows.items.map(\.id), [101])
        XCTAssertEqual(browser.rows.displayed?.query.q, "")
        XCTAssertEqual(browser.scope.query.q, "demo")
        XCTAssertEqual(source.calls.count, 2)

        // 3. Pull once: during Hub refresh, advance revision 1 -> 2 and start the debounced observer.
        // Return from Hub refresh before debounce expires and fail the pull's page request.
        var observerTask: Task<Void, Never>?
        let pullTask = Task {
            await browser.pullToRefresh(
                refreshHub: {
                    revision = 2
                    observerTask = Task {
                        await browser.runQuery(revision: revision, retry: 0, active: true, from: source, clock: clock)
                    }
                    await clock.settle()
                },
                currentRevision: { revision },
                retry: 0,
                from: source,
                clock: clock
            )
        }
        for _ in 0..<32 where source.pendingPageCount == 0 {
            await Task.yield()
        }
        XCTAssertEqual(source.calls.count, 3)
        XCTAssertEqual(source.pendingPageCount, 1)
        await source.resolveNextPage(.failure(.invalidResponse))
        await pullTask.value
        XCTAssertEqual(source.calls.count, 3)
        XCTAssertEqual(browser.rows.error, HubError.invalidResponse.localizedDescription)

        // 4. Advance clock past debounce: observer must consume the completed pull attempt, not issue a 2nd call.
        await clock.advance(to: 600)
        await observerTask?.value
        XCTAssertEqual(source.calls.count, 3)
        XCTAssertEqual(source.pendingPageCount, 0)
        XCTAssertEqual(browser.rows.error, HubError.invalidResponse.localizedDescription)
        XCTAssertEqual(browser.rows.items.map(\.id), [101])

        // 5. Later same-revision pull is still allowed.
        let secondPull = Task {
            await browser.pullToRefresh(
                refreshHub: {},
                currentRevision: { revision },
                retry: 0,
                from: source,
                clock: clock
            )
        }
        await clock.settle()
        XCTAssertEqual(source.calls.count, 4)
        await source.resolveNextPage(.failure(.offline))
        await secondPull.value
        XCTAssertEqual(browser.rows.error, HubError.offline.localizedDescription)

        // 6. Explicit retry (retry = 1) still executes and recovers.
        let retryTask = Task {
            await browser.runQuery(revision: revision, retry: 1, active: true, from: source, clock: clock)
        }
        await clock.advance(to: 900)
        XCTAssertEqual(source.calls.count, 5)
        await source.resolveNextPage(.success(loadPage([loadItem(202)])))
        await retryTask.value
        XCTAssertNil(browser.rows.error)
        XCTAssertEqual(browser.rows.items.map(\.id), [202])
    }
}
