import Foundation
import Observation

enum ReaderDestination: String, CaseIterable {
    case conversations, codes, sources

    var title: String {
        switch self {
        case .conversations: String(localized: "Conversations")
        case .codes: String(localized: "Codes")
        case .sources: String(localized: "Sources")
        }
    }

    var shortcut: String { self == .conversations ? String(localized: "All conversations") : title }

    func unreadBadge(online: Bool, globalUnread: Int64?) -> Int? {
        guard self == .conversations, online, let globalUnread, globalUnread > 0 else { return nil }
        return Int(clamping: globalUnread)
    }

    var symbol: String {
        switch self {
        case .conversations: "bubble.left.and.bubble.right"
        case .codes: "number.square"
        case .sources: "rectangle.portrait"
        }
    }
}

enum ReaderLayout {
    case compact, double, triple

    // These are content budgets, not device breakpoints. Only request an extra
    // pane when both the message text and interactive list still have room.
    static func resolve(width: CGFloat, compact: Bool, accessibility: Bool) -> Self {
        let list: CGFloat = accessibility ? 400 : 310
        let reader: CGFloat = accessibility ? 520 : 370
        guard !compact, width >= list + reader else { return .compact }
        return width >= list + reader + (accessibility ? 280 : 230) ? .triple : .double
    }
}

/// Transient only. A local name and selected number never become query items.
struct LocalNumber: Equatable {
    let name: String
    let phone: String

    init?(name: String, number: String) {
        guard let phone = Self.canonical(number) else { return nil }
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.phone = phone
    }

    func matches(_ sender: String) -> Bool {
        Self.canonical(sender) == phone
    }

    private static func canonical(_ raw: String) -> String? {
        let compact = raw.filter { !$0.isWhitespace && !"()-.".contains($0) }
        let digits = compact.hasPrefix("+") ? compact.dropFirst() : compact[...]
        guard (7...20).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        // Equate only unambiguous mainland mobile numbers. Preserve the
        // international prefix everywhere else. Never compare by suffix.
        if compact.hasPrefix("+86") || compact.hasPrefix("0086") {
            let local = compact.dropFirst(compact.hasPrefix("+") ? 3 : 4)
            if local.count == 11, local.first == "1",
                let second = local.dropFirst().first, "3456789".contains(second)
            {
                return String(local)
            }
        }
        return compact
    }
}

extension Message {
    var sent: Bool { direction == "out" }
    var directionLabel: String {
        sent ? String(localized: "Sent by source phone") : String(localized: "Received")
    }
    var receivedDate: Date { Date(timeIntervalSince1970: Double(timestamp) / 1000) }
    var containsCode: Bool { direction == "in" && !analysis.otp.isEmpty }

    func codeAvailable(at milliseconds: Int64) -> Bool {
        containsCode && (analysis.expiresAt <= 0 || analysis.expiresAt > milliseconds)
    }

    func preview(hidden: Bool) -> String {
        if hidden { return String(localized: "Message hidden") }
        if containsCode { return String(localized: "Verification code") }
        return sent ? String(localized: "Sent by me · \(body)") : body
    }
}

/// Separate the verified authority from the full URL. The user sees the
/// destination before invoking the system, with no link preview request.
struct MessageLink: Identifiable, Sendable {
    let id: URL
    let authority: String

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "https",
            let host = url.host, !host.isEmpty, host.allSatisfy(\.isASCII),
            !host.contains("%"), url.user == nil, url.password == nil,
            (1...65535).contains(url.port ?? 443)
        else { return nil }
        id = url
        authority = host + (url.port.map { ":\($0)" } ?? "")
    }
}

enum ResultKind: Hashable {
    case conversations, messages
}

struct SearchScope: Equatable {
    var query = MessageQuery()
    var result: ResultKind = .conversations
    var local: LocalNumber?

    var effective: Self {
        guard local != nil else { return self }
        return Self(query: MessageQuery(), result: .conversations, local: local)
    }

    var filtered: Bool { query != MessageQuery() || local != nil }

    func permitsFocus(_ message: Message, id: Int64, aiEnabled: Bool) -> Bool {
        guard message.id == id, message.sender == query.sender else { return false }
        // The exact-ID lookup is unfiltered. Reapply the visible scope before
        // displaying the hit, including an analysis change that removed a code.
        return query.matches(message, aiEnabled: aiEnabled)
    }
}

extension MessageQuery {
    var hasFilters: Bool {
        !device.isEmpty || !sim.isEmpty || !sender.isEmpty || !group.isEmpty
    }

    func thread(for rawPeer: String) -> Self {
        var value = self
        value.sender = rawPeer
        return value
    }
}

@MainActor @Observable
final class ThreadState {
    let sender: String
    private(set) var focusID: Int64?
    let rows = PagedReader()
    private(set) var filter: MessageQuery
    var scope: SearchScope { SearchScope(query: filter.thread(for: sender), result: .messages) }
    var anchor: Int64?
    var newMessages = false
    private(set) var insertedAtBottom: Int64?

    var canJump: Bool {
        guard focusedMessage == nil, let latest = rows.items.first else { return false }
        return newMessages || (anchor != nil && anchor != latest.id)
    }

    func jumpToLatest() {
        anchor = rows.items.first?.id
        newMessages = false
    }
    var focusedMessage: Message?
    var lookupFailed = false
    var inspectID: Int64?

    init(sender: String, filter: MessageQuery = MessageQuery(), focusID: Int64? = nil) {
        self.sender = sender
        self.focusID = focusID
        self.filter = filter
    }

    var fullThread: Bool { scope.query == MessageQuery(sender: sender) }

    func showFullThread() {
        rows.clear()
        filter = MessageQuery()
        newMessages = false
    }

    func showRecent() {
        focusID = nil
        focusedMessage = nil
        lookupFailed = false
        anchor = rows.items.first?.id
    }

    var readBoundary: Message? {
        guard fullThread, rows.displayed == scope, rows.error == nil, focusedMessage == nil,
            !lookupFailed, let anchor, anchor > 0
        else { return nil }
        return rows.items.first { $0.id == anchor && $0.sender == sender }
    }

    func reload(from store: any ReaderPageSource) async {
        let expected = scope
        let firstLoad = rows.displayed != expected
        let last = rows.items.first
        let wasCached = rows.cached
        let reading = anchor == last?.id ? nil : anchor
        await rows.load(expected, from: store, preserving: reading)
        guard !Task.isCancelled, scope == expected, rows.displayed == expected, rows.error == nil else { return }
        insertedAtBottom = nil
        if let focusID, !rows.items.contains(where: { $0.id == focusID }) {
            // A hit on an old search page can be far behind the current tail.
            // Never pretend that the intervening context was already fetched.
            let hit = try? await store.lookup(id: focusID, sender: sender)
            guard !Task.isCancelled, scope == expected, self.focusID == focusID else { return }
            focusedMessage = hit.flatMap {
                expected.permitsFocus($0, id: focusID, aiEnabled: store.showsAIResults) ? $0 : nil
            }
            lookupFailed = focusedMessage == nil
        } else {
            focusedMessage = nil
            lookupFailed = false
        }
        let latest = rows.items.first
        let arrived: Bool
        if let latest, let last, !firstLoad, !wasCached, !rows.cached, !latest.historical {
            arrived = (latest.timestamp, latest.id) > (last.timestamp, last.id)
        } else {
            arrived = false
        }
        // Recheck the live anchor after the request. The reader may have scrolled during I/O.
        if firstLoad, let focusID, rows.items.contains(where: { $0.id == focusID }) {
            anchor = focusID
            newMessages = false
        } else if firstLoad || last == nil || anchor == last?.id {
            jumpToLatest()
            if arrived && focusedMessage == nil { insertedAtBottom = latest?.id }
        } else if arrived {
            newMessages = true
        }
    }
}

@MainActor @Observable
final class BrowserState {
    let destination: ReaderDestination
    let rows = PagedReader()
    var scope: SearchScope {
        didSet {
            guard oldValue != scope else { return }
            rows.cancel()
            thread = nil
            anchor = nil
            highlightedID = nil
            senderDraft = nil
            categoryRemoved = false
        }
    }
    var thread: ThreadState?
    var anchor: Int64?
    var highlightedID: Int64?
    var searchPresented = false
    var senderDraft: String?
    private(set) var categoryRemoved = false
    var totals: [String: Int64] = [:]
    var totalsKey: CountRequest?

    var pickingContact = false
    var invalidNumber = false
    var localNumber: LocalNumber?

    init(_ destination: ReaderDestination) {
        self.destination = destination
        self.scope = Self.initial(destination)
    }

    static func initial(_ destination: ReaderDestination) -> SearchScope {
        destination == .codes
            ? SearchScope(query: MessageQuery(group: "otp"), result: .messages)
            : SearchScope()
    }

    var isCodes: Bool { destination == .codes }

    var hasFilters: Bool {
        var query = scope.query
        if isCodes { query.group = "" }
        return query.hasFilters
    }

    func clearFilters() {
        scope.query = MessageQuery(q: scope.query.q, group: isCodes ? "otp" : "")
    }

    func chooseSource(_ device: String, line: String = "") {
        var next = scope
        next.local = nil
        next.query.device = device
        next.query.sim = device.isEmpty ? "" : line
        scope = next
    }

    func chooseGroup(_ group: MessageGroup) {
        guard !isCodes else { return }
        var next = scope
        next.local = nil
        next.query.group = group.rawValue
        scope = next
    }

    func reconcileCategory(aiEnabled: Bool) {
        let allowed = MessageGroup.allowed(ai: aiEnabled)
        if !allowed.contains(where: { $0.rawValue == scope.query.group }) {
            removeUnavailableCategory()
        }
    }

    func removeUnavailableCategory() {
        guard !isCodes, !scope.query.group.isEmpty else { return }
        scope.query.group = ""
        categoryRemoved = true
    }

    func applySender() {
        guard let senderDraft else { return }
        scope.query.sender = senderDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        self.senderDraft = nil
    }

    func reset() {
        let initial = Self.initial(destination)
        if scope != initial { rows.clear() }
        scope = initial
        searchPresented = false
        categoryRemoved = false
        senderDraft = nil
        pickingContact = false
        highlightedID = nil
        thread = nil
        anchor = nil
    }

    func canOpen(_ item: Message) -> Bool {
        rows.displayed == scope.effective && rows.items.contains { $0.id == item.id }
    }

    func select(_ item: Message) {
        guard canOpen(item), let displayed = rows.displayed else { return }
        anchor = item.id
        highlightedID = item.id
        thread = ThreadState(
            sender: item.sender,
            filter: displayed.query,
            focusID: displayed.result == .messages || displayed.filtered ? item.id : nil
        )
    }

    func pick(_ number: LocalNumber) {
        guard scope.local != number else { return }
        localNumber = number
        reset()
        scope.local = number
    }

    func clearContact() {
        localNumber = nil
        if scope.local != nil { reset() }
    }
}

// Only the kind of screen participates in navigation. All private selection
// data stays in this window's browser and thread objects.
enum CompactRoute: Hashable {
    case codes, sources, sourceDetail, inboxThread, codeThread, settings
}

@MainActor @Observable
final class ReaderScene {
    let id: UUID
    var destination = ReaderDestination.conversations
    let inbox = BrowserState(.conversations)
    let codes = BrowserState(.codes)
    var selectedSource: String?
    var settingsPresented = false
    var now: Int64 = 0

    init(id: UUID) { self.id = id }

    var compactPath: [CompactRoute] {
        var path: [CompactRoute] = []
        switch destination {
        case .codes:
            path.append(.codes)
            if codes.thread != nil { path.append(.codeThread) }
        case .sources:
            path.append(.sources)
            if selectedSource != nil { path.append(.sourceDetail) }
        case .conversations:
            if inbox.thread != nil { path.append(.inboxThread) }
        }
        if settingsPresented { path.append(.settings) }
        return path
    }

    // Only completed back navigation writes a shorter prefix. A layout
    // change or cancelled interactive pop must never rebuild the thread.
    func pop(to path: [CompactRoute]) {
        let current = compactPath
        guard current.starts(with: path), path.count < current.count else { return }
        for route in current.dropFirst(path.count).reversed() {
            switch route {
            case .settings: settingsPresented = false
            case .codeThread: codes.thread = nil
            case .inboxThread: inbox.thread = nil
            case .sourceDetail: selectedSource = nil
            case .codes, .sources: destination = .conversations
            }
        }
    }

    func navigate(to destination: ReaderDestination) {
        switch destination {
        case .conversations: showInbox()
        case .codes: self.destination = .codes
        case .sources:
            selectedSource = nil
            self.destination = .sources
        }
    }

    var hasDetail: Bool {
        destination == .sources ? selectedSource != nil : (destination == .codes ? codes : inbox).thread != nil
    }

    var visiblePeer: String? {
        guard !settingsPresented else { return nil }
        return switch destination {
        case .conversations: inbox.thread?.sender
        case .codes: codes.thread?.sender
        case .sources: nil
        }
    }

    func showInbox() {
        destination = .conversations
        settingsPresented = false
        codes.senderDraft = nil
        codes.pickingContact = false
        inbox.reset()
    }

    func open(sender: String, messageID: Int64?, filter: MessageQuery, origin: ReaderDestination = .conversations) {
        let browser = origin == .codes ? codes : inbox
        destination = browser.destination
        browser.scope.query = filter
        if browser.isCodes { browser.scope.query.group = "otp" }
        browser.thread = ThreadState(sender: sender, filter: filter, focusID: messageID)
    }

    func showSource(_ device: String, line: String = "") {
        let next = SearchScope(query: MessageQuery(sim: line, device: device))
        destination = .conversations
        if inbox.scope != next { inbox.reset() }
        inbox.thread = nil
        inbox.scope = next
    }

    func title(for sender: String, alias: String, store: ReaderStore) -> String {
        if let number = inbox.localNumber, !number.name.isEmpty, number.matches(sender) {
            return number.name
        }
        if let shared = store.contacts[sender], !shared.isEmpty { return shared }
        return alias.isEmpty ? sender : alias
    }
}
