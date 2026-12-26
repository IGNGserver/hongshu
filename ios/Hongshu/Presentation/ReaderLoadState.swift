import Foundation

enum ReaderLoadTiming {
    static let indicatorDelayMilliseconds = 150
    static let searchDebounceMilliseconds = 300
}

protocol ReaderClock: Sendable {
    func sleep(milliseconds: Int) async throws
}

struct ContinuousReaderClock: ReaderClock {
    func sleep(milliseconds: Int) async throws {
        guard milliseconds > 0 else { return }
        try await Task.sleep(for: .milliseconds(milliseconds))
    }
}

enum PagedLoadIntent: Equatable, Sendable {
    case initial(SearchScope)
    case switching(SearchScope)
    case refreshing(SearchScope)
    case appending(SearchScope)

    var scope: SearchScope {
        switch self {
        case let .initial(scope), let .switching(scope), let .refreshing(scope), let .appending(scope):
            scope
        }
    }

    var isAppending: Bool {
        if case .appending = self { return true }
        return false
    }
}

enum RootWindowState: Equatable, Sendable {
    case locked(failure: String?)
    case startupFailure(message: String)
    case ready
    case restoring(showIndicator: Bool)

    static func resolve(
        locked: Bool,
        ready: Bool,
        hasSession: Bool,
        failure: String?,
        delayElapsed: Bool
    ) -> Self {
        if locked { return .locked(failure: failure) }
        if !ready, hasSession, let failure { return .startupFailure(message: failure) }
        if ready { return .ready }
        return .restoring(showIndicator: delayElapsed)
    }
}

enum SourceDirectoryState: Equatable, Sendable {
    case loading(showIndicator: Bool)
    case failure(message: String)
    case empty
    case loaded

    static func resolve(
        hasMetadata: Bool,
        deviceCount: Int,
        online: Bool,
        syncing: Bool,
        failure: String?,
        delayElapsed: Bool
    ) -> Self {
        if !hasMetadata {
            if !online || (failure != nil && !syncing) {
                return .failure(message: failure ?? HubError.offline.localizedDescription)
            }
            return .loading(showIndicator: delayElapsed)
        }
        return deviceCount == 0 ? .empty : .loaded
    }
}

enum BrowserEmptyKind: Equatable, Sendable {
    case offlineCache
    case noLocalContactMatches
    case noFilterMatches
    case noSearchMatches
    case noCodes
    case noConversations
}

enum BrowserPrimaryState: Equatable, Sendable {
    case locked
    case failure(message: String)
    case staleFailure(message: String)
    case initialLoading(showIndicator: Bool, scanned: Int?)
    case updatingStale(showIndicator: Bool, scanned: Int?)
    case content(refreshing: Bool, appending: Bool, bannerError: String?, appendError: String?)
    case empty(BrowserEmptyKind)

    var allowsRowInteraction: Bool {
        if case .content = self { return true }
        return false
    }

    @MainActor
    static func resolve(browser: BrowserState, locked: Bool) -> Self {
        if locked { return .locked }
        let rows = browser.rows
        let target = browser.scope.effective
        let matchesScope = rows.displayed == target
        let currentError = rows.errorScope == target ? rows.error : nil
        let scannedCount = target.local != nil ? rows.scanned : nil

        if let currentError, !rows.errorWasAppend {
            if matchesScope, !rows.items.isEmpty {
                return .content(
                    refreshing: rows.intent == .refreshing(target),
                    appending: rows.intent == .appending(target),
                    bannerError: currentError,
                    appendError: nil
                )
            }
            if !rows.items.isEmpty {
                return .staleFailure(message: currentError)
            }
            return .failure(message: currentError)
        }

        if !matchesScope {
            if rows.items.isEmpty {
                return .initialLoading(showIndicator: browser.indicatorVisible, scanned: scannedCount)
            }
            return .updatingStale(showIndicator: browser.indicatorVisible, scanned: scannedCount)
        }

        if !rows.items.isEmpty {
            return .content(
                refreshing: rows.intent == .refreshing(target),
                appending: rows.intent == .appending(target),
                bannerError: nil,
                appendError: rows.errorWasAppend ? currentError : nil
            )
        }

        return .empty(browser.emptyKind(cached: rows.cached))
    }
}

enum ThreadPrimaryState: Equatable, Sendable {
    case locked
    case focusedHit(Message, bannerError: String? = nil)
    case failure(message: String)
    case initialLoading(showIndicator: Bool)
    case updatingStale(showIndicator: Bool)
    case messages(refreshing: Bool, loadingEarlier: Bool, bannerError: String?, earlierError: String?)
    case empty

    @MainActor
    static func resolve(thread: ThreadState, locked: Bool) -> Self {
        if locked { return .locked }
        let rows = thread.rows
        let target = thread.scope.effective
        let matchesScope = rows.displayed == target
        let currentError = rows.errorScope == target ? rows.error : nil

        if matchesScope, !thread.initialFocusLoad, let focused = thread.focusedMessage {
            return .focusedHit(focused, bannerError: currentError)
        }

        if let currentError, !rows.errorWasAppend, (!matchesScope || rows.items.isEmpty) {
            return .failure(message: currentError)
        }

        if thread.resolvingFocus || !matchesScope {
            if rows.items.isEmpty || thread.initialFocusLoad {
                return .initialLoading(showIndicator: thread.indicatorVisible)
            }
            return .updatingStale(showIndicator: thread.indicatorVisible)
        }

        if !rows.items.isEmpty {
            return .messages(
                refreshing: rows.intent == .refreshing(target),
                loadingEarlier: rows.intent == .appending(target),
                bannerError: !rows.errorWasAppend ? currentError : nil,
                earlierError: rows.errorWasAppend ? currentError : nil
            )
        }

        return .empty
    }
}

struct QueryExecutionKey: Equatable, Sendable {
    let scope: SearchScope
    let revision: Int
    let retry: Int
}

/// A key identifies work that can be shared. Only the specific attempt that
/// started the work may publish its completion, even if the key is reused.
@MainActor
final class QueryLoader {
    private(set) var attemptID = UUID()
    private var key: QueryExecutionKey?
    private var task: Task<Void, Never>?
    private(set) var completedKey: QueryExecutionKey?

    func cancel() {
        task?.cancel()
        task = nil
        key = nil
        attemptID = UUID()
    }

    func run(_ key: QueryExecutionKey, since attemptBeforeWait: UUID? = nil,
             load: @escaping @MainActor () async -> Bool,
             onFinish: @escaping @MainActor () -> Void = {}) async {
        if self.key == key {
            if let task {
                await task.value
                return
            }
            // Another caller (observer or pull) may have already finished (even
            // failed) while this caller suspended on Hub refresh or debounce.
            if let attemptBeforeWait, attemptBeforeWait != attemptID { return }
        }
        cancel()
        self.key = key
        completedKey = nil
        let id = attemptID
        let request = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let committed = await load()
            guard self.attemptID == id else { return }
            self.task = nil
            if committed { self.completedKey = key }
            onFinish()
        }
        task = request
        await request.value
    }
}
