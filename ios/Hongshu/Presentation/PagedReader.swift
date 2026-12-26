import Foundation
import Observation

@MainActor
protocol ReaderPageSource: AnyObject {
    var showsAIResults: Bool { get }
    func conversations(_ query: MessageQuery, cursor: String?) async throws -> ReaderPage
    func messages(_ query: MessageQuery, before: Int64?) async throws -> ReaderPage
    func lookup(id: Int64, sender: String) async throws -> Message?
}

extension ReaderStore: ReaderPageSource {
    var showsAIResults: Bool { me?.aiEnabled == true }
}

/// A validated result window. It never advances the reliable sync cursor.
struct PageWindow {
    private(set) var items: [Message] = []
    private(set) var cached = false
    private(set) var more = false
    private(set) var nextCursor: String?
    private(set) var before: Int64?
    private(set) var scanned = 0
    private var head: Int64?
    private var epoch: Int64?
    private var seenCursors: Set<String> = []
    private var seenIDs: Set<Int64> = []
    private var seenPeers: Set<String> = []

    mutating func add(_ page: ReaderPage, for scope: SearchScope) throws {
        if let epoch, epoch != page.epoch { throw HubError.epochChanged }
        if epoch != nil, cached != page.cached { throw HubError.cursorReset }
        if scope.result == .conversations {
            if epoch != nil, head != page.head { throw HubError.cursorReset }
            if !page.cached, page.head == nil { throw HubError.cursorReset }
            if page.more {
                guard let next = page.nextCursor, !next.isEmpty,
                    seenCursors.insert(next).inserted
                else { throw HubError.cursorReset }
            }
        }
        if page.more, page.messages.isEmpty { throw HubError.cursorReset }
        for message in page.messages {
            guard message.id > 0, seenIDs.insert(message.id).inserted else {
                throw HubError.cursorReset
            }
            if scope.result == .conversations {
                guard seenPeers.insert(message.sender).inserted,
                    page.head.map({ $0 >= message.id }) ?? page.cached
                else { throw HubError.cursorReset }
            }
            guard scope.query.sender.isEmpty || message.sender == scope.query.sender,
                scope.query.device.isEmpty || message.deviceID == scope.query.device,
                scope.query.sim.isEmpty || message.receiver == scope.query.sim
            else {
                throw HubError.cursorReset
            }
            if let local = scope.local, !local.matches(message.sender) { continue }
            items.append(message)
        }
        scanned += page.messages.count
        cached = page.cached
        epoch = page.epoch
        head = page.head
        more = page.more
        nextCursor = page.nextCursor
        before = page.messages.last?.id
    }
}

/// One per visible browser or thread. Keep the previous successful result
/// visible until a replacement is ready, including during incremental search.
@MainActor @Observable
final class PagedReader {
    private var window = PageWindow()
    private(set) var grouping: [Int64: MessageGrouping] = [:]

    func updateGrouping() {
        guard let displayed, displayed.result == .messages, !displayed.query.sender.isEmpty else {
            grouping = [:]
            return
        }
        let query = displayed.query
        grouping = MessageGrouping.layout(items, filtered: query != MessageQuery(sender: query.sender))
    }

    private var generation = UUID()
    private(set) var displayed: SearchScope?
    private(set) var intent: PagedLoadIntent?
    var loading: Bool { intent != nil }
    private(set) var scanned = 0
    private(set) var error: String?
    private(set) var errorScope: SearchScope?
    private(set) var errorWasAppend = false
    private(set) var groupUnavailable = false

    var items: [Message] { window.items }
    var cached: Bool { window.cached }
    var more: Bool { window.more }

    func cancel(for target: SearchScope? = nil) {
        generation = UUID()
        intent = nil
        if let effective = target?.effective, errorScope != effective {
            error = nil
            errorScope = nil
            errorWasAppend = false
        }
    }

    func clear() {
        grouping = [:]
        cancel()
        window = PageWindow()
        displayed = nil
        error = nil
        errorScope = nil
        errorWasAppend = false
        scanned = 0
    }

    @discardableResult
    func load(_ scope: SearchScope, from store: any ReaderPageSource, append: Bool = false,
              preserving anchor: @MainActor () -> Int64? = { nil },
              beforeCommit: @MainActor (PageWindow) async throws -> Void = { _ in }) async -> Bool {
        let request = scope.effective
        if append, loading || !more || displayed != request { return false }

        let token = UUID()
        generation = token
        if append {
            intent = .appending(request)
            scanned = window.scanned
        } else if displayed == nil {
            intent = .initial(request)
            scanned = 0
        } else if displayed != request {
            intent = .switching(request)
            scanned = 0
        } else {
            intent = .refreshing(request)
            scanned = 0
        }
        error = nil
        errorScope = nil
        errorWasAppend = false
        groupUnavailable = false
        defer { if generation == token { intent = nil } }

        // When a refresh interrupts browsing, retain the depth of the current
        // query. A new search starts at the first page.
        let target = displayed == request && !append ? window.scanned : 0
        var candidate = append ? window : PageWindow()
        var restarted = false
        var fetchedExtraPage = false
        do {
            repeat {
                do {
                    try Task.checkCancellation()
                    let page: ReaderPage
                    switch request.result {
                    case .conversations:
                        page = try await store.conversations(request.query, cursor: candidate.nextCursor)
                    case .messages:
                        page = try await store.messages(request.query, before: candidate.before)
                    }
                    try Task.checkCancellation()
                    guard token == generation else { return false }
                    try candidate.add(page, for: request)
                    scanned = candidate.scanned
                } catch HubError.cursorReset where !restarted && request.result == .conversations {
                    // An invalid cursor or changed head invalidates the entire chain.
                    guard token == generation else { return false }
                    restarted = true
                    candidate = PageWindow()
                    scanned = 0
                    continue
                }
                // A new tail can shift the oldest visible record onto the following page.
                // Fetch at most one extra page if the anchor was displaced.
                if !candidate.more { break }
                if request.local == nil && candidate.scanned >= target {
                    if !append, request.result == .messages, !fetchedExtraPage,
                       let id = anchor(), !candidate.items.contains(where: { $0.id == id }) {
                        fetchedExtraPage = true
                        continue
                    }
                    break
                }
            } while true
            // Resolve any dependent navigation against the candidate while the
            // last committed window (including its arrival baseline) stays live.
            try await beforeCommit(candidate)
            guard token == generation, !Task.isCancelled else { return false }
            window = candidate
            displayed = request
            updateGrouping()
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard token == generation, !Task.isCancelled else { return false }
            if case HubError.aiDisabled = error { groupUnavailable = true }
            self.error = error.localizedDescription
            self.errorScope = request
            self.errorWasAppend = append
            return false
        }
    }
}
