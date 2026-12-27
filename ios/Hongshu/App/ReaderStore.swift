import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// All scenes use this single session owner. Network work is cancellable and SQLite
/// mutations live on ReaderCache. The UUID also fences actions held by old views.
@MainActor @Observable
final class ReaderStore {
    let vault: any CredentialVault
    let platform: any ReaderPlatform
    let defaults: UserDefaults
    var identity = UUID()
    var ready = false
    var locked: Bool
    var appLock: Bool
    var online = false
    var syncing = false
    var connected = false
    var failure: String?
    var revision = 0
    var suggestion: Message?
    var openInbox = UUID()
    @ObservationIgnored private var consumedInbox: UUID?

    func consumeInbox(_ request: UUID, in scene: UUID) -> Bool {
        guard openInbox == request, consumedInbox != request, activeScenes.last == scene else { return false }
        consumedInbox = request
        return true
    }
    var appearance: ReaderAppearance {
        didSet { defaults.set(appearance.rawValue, forKey: "appearance") }
    }
    var hidePreviews: Bool {
        didSet { defaults.set(hidePreviews, forKey: "hidePreviews") }
    }
    var reminderMode: ReminderMode {
        didSet { defaults.set(reminderMode.rawValue, forKey: "reminderMode") }
    }
    var webConfirmed: Date? {
        didSet { defaults.set(webConfirmed, forKey: "webConfirmed") }
    }
    var refreshRequested: Date? {
        didSet { defaults.set(refreshRequested, forKey: "refreshRequested") }
    }
    var refreshExecuted: Date? {
        didSet { defaults.set(refreshExecuted, forKey: "refreshExecuted") }
    }
    var refreshState: String {
        didSet { defaults.set(refreshState, forKey: "refreshState") }
    }
    var notification = NotificationAccess()
    var notificationStatus: String { notification.description }
    var notificationDenied: Bool { notification.denied }
    var refreshStatus: String { coreText(refreshState) }

    var session: Session?
    var state: CachedState?
    var serverClock: ServerClock?
    var signedIn: Bool { session != nil && me != nil && !locked }
    var me: HubInfo? { state?.point.info }
    var devices: [Device] { state?.metadata?.devices ?? [] }
    var sims: [SIM] { state?.metadata?.sims ?? [] }
    var contacts: [String: String] { state?.metadata?.contacts ?? [:] }
    var lastSync: Date? { state?.point.lastSync }
    var origin: String { session?.identity.origin ?? "" }
    var syncCursor: Int64 { state?.point.cursor ?? 0 }
    var cacheCount: Int { state?.count ?? 0 }
    var pendingReads: Int { state?.point.pending.count ?? 0 }
    var canOfferWebPush: Bool { online && me?.privateWebPush == true }
    var now: Int64 { serverClock?.current() ?? Date.now.milliseconds }

    var activeScenes = [UUID]()
    var displayed = [UUID: String]()
    var inboxRequested = false
    var constrained = false
    var reachable = true
    @ObservationIgnored var routes = [UUID: (sender: String, messageID: Int64?, filter: MessageQuery, destination: ReaderDestination)]()
    @ObservationIgnored var working = false
    @ObservationIgnored private var lifecycleID: UUID?
    @ObservationIgnored private var lifecycleTask: Task<Void, Never>?
    @ObservationIgnored var authenticating = false
    @ObservationIgnored var dirty = false
    @ObservationIgnored var forceCatchUp = false
    @ObservationIgnored var retryAfter: Date?
    @ObservationIgnored var worker: Task<Void, Never>?
    @ObservationIgnored var poller: Task<Void, Never>?
    @ObservationIgnored var stream: Task<Void, Never>?
    @ObservationIgnored var socket: URLSessionWebSocketTask?
    @ObservationIgnored var backgroundWork: Task<Bool, Never>?
    @ObservationIgnored var revokeToken: @Sendable (HubOrigin, String) async throws -> Void = { origin, token in
        let hub = HubClient.revocation(origin: origin)
        try await hub.logout(token: token)
    }

    init(vault: any CredentialVault, platform: any ReaderPlatform, defaults: UserDefaults = .standard) {
        self.vault = vault
        self.platform = platform
        self.defaults = defaults
        appLock = defaults.bool(forKey: "appLock")
        locked = defaults.bool(forKey: "appLock")
        hidePreviews = defaults.bool(forKey: "hidePreviews")
        appearance = ReaderAppearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system
        reminderMode = ReminderMode(rawValue: defaults.string(forKey: "reminderMode") ?? "") ?? .inApp
        webConfirmed = defaults.object(forKey: "webConfirmed") as? Date
        refreshRequested = defaults.object(forKey: "refreshRequested") as? Date
        refreshExecuted = defaults.object(forKey: "refreshExecuted") as? Date
        refreshState = defaults.string(forKey: "refreshState") ?? "notScheduled"
    }

    func ensureCurrent(_ generation: UUID, sceneID: UUID? = nil) throws {
        try Task.checkCancellation()
        guard generation == identity, !locked, platform.protectedDataAvailable else { throw HubError.staleAction }
        if let sceneID, !activeScenes.contains(sceneID) { throw HubError.locked }
    }

    func testConnection(origin: String) async throws {
        let client = HubClient(origin: try HubOrigin(origin))
        try await client.testConnection()
    }

    private func waitForLifecycle() async {
        while let task = lifecycleTask {
            await task.value
        }
    }

    private func performLifecycle<T: Sendable>(
        cancellable: Bool = false,
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        await waitForLifecycle()
        let id = UUID()
        lifecycleID = id
        var outcome: Result<T, Error>?
        let task = Task { @MainActor in
            working = true
            defer {
                working = false
                if self.lifecycleID == id {
                    self.lifecycleID = nil
                    self.lifecycleTask = nil
                }
            }
            do {
                outcome = .success(try await operation())
            } catch {
                outcome = .failure(error)
            }
        }
        lifecycleTask = task
        if cancellable {
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        } else {
            await task.value
        }
        return try (outcome ?? .failure(CancellationError())).get()
    }

    func login(origin: String, name: String, password: String) async throws {
        try await performLifecycle(cancellable: true) { [self] in
            guard session == nil, !locked, !activeScenes.isEmpty else { throw HubError.staleAction }
            let generation = identity
            let address = try HubOrigin(origin)
            let hub = HubClient(origin: address)
            let login = try await hub.login(name: name, password: password)
            let credential = ViewerIdentity(installation: UUID(), origin: address.value,
                                            deviceID: login.device.id, token: login.token)
            var cache: ReaderCache?
            do {
                try ensureCurrent(generation)
                guard login.device.isViewer, !login.token.isEmpty else { throw HubError.unsupportedViewer }
                let info = try await hub.me(token: login.token)
                try ensureCurrent(generation)
                try info.validate(deviceID: credential.deviceID)
                let database = ReaderCache(file: try vault.database(for: credential))
                cache = database
                _ = try await database.open(deviceID: credential.deviceID)
                try ensureCurrent(generation)
                let admitted = try await database.admit(info, deviceID: credential.deviceID)
                try ensureCurrent(generation)
                guard !activeScenes.isEmpty else { throw HubError.locked }
                try vault.save(credential)
                self.identity = UUID()
                self.session = Session(identity: credential, hub: hub, cache: database)
                state = admitted
                failure = nil
                online = true
                ready = true
                startLiveSync()
            } catch {
                await cache?.close()
                if identity == generation { try? vault.erase() }
                // Fire-and-forget revocation on a fast-fail client so login errors surface immediately.
                let revokeFn = self.revokeToken
                let token = login.token
                Task.detached(priority: .utility) {
                    try? await revokeFn(address, token)
                }
                throw (error as? HubError) ?? HubError.storage
            }
        }
    }

    func restore() async throws {
        try await performLifecycle(cancellable: true) { [self] in
            guard !locked, platform.protectedDataAvailable else { throw HubError.locked }
            let generation = identity
            guard let credential = try vault.load() else {
                clearPreferences()
                ready = true
                return
            }
            let hub = HubClient(origin: try HubOrigin(credential.origin))
            let cache = ReaderCache(file: try vault.database(for: credential))
            let saved = try await cache.open(deviceID: credential.deviceID)
            try ensureCurrent(generation)
            session = Session(identity: credential, hub: hub, cache: cache)
            state = saved
            ready = saved != nil
        }
    }

    func becameActive(_ scene: UUID) async {
        guard !activeScenes.contains(scene) else { return }
        activeScenes.append(scene)
        if let task = backgroundWork {
            task.cancel()
            _ = await task.value
        }
        await waitForLifecycle()
        guard activeScenes.contains(scene), !working else { return }
        if locked {
            if !appLock && platform.protectedDataAvailable { await unlock() }
            return
        }
        do {
            if !ready, session == nil { try await restore() }
            guard !activeScenes.isEmpty, !locked else { return }
            startLiveSync()
            notification = await platform.access(request: false)
        } catch is CancellationError {
            return
        } catch {
            locked = true
            failure = ((error as? HubError) ?? .storage).localizedDescription
        }
    }

    func resignActive(_ scene: UUID, background: Bool) {
        activeScenes.removeAll { $0 == scene }
        guard activeScenes.isEmpty else { return }
        stopLiveSync()
        if background {
            scheduleIfNeeded()
            if appLock { lock() }
        }
    }

    func lock() {
        locked = true
        ready = false
        detach()
    }

    func unlock() async {
        guard locked, !authenticating, !activeScenes.isEmpty, platform.protectedDataAvailable else { return }
        authenticating = true
        defer { authenticating = false }
        let generation = identity
        do {
            if appLock { try await platform.authenticate() }
            await waitForLifecycle()
            guard identity == generation, locked, platform.protectedDataAvailable else { return }
            failure = nil
            locked = false
            try await restore()
            startLiveSync()
        } catch {
            guard generation == identity else { return }
            locked = true
            failure = ((error as? HubError) ?? .storage).localizedDescription
        }
    }

    func setAppLock(_ enabled: Bool) async throws {
        let generation = identity
        try await platform.authenticate()
        try ensureCurrent(generation)
        appLock = enabled
        defaults.set(enabled, forKey: "appLock")
    }

    @discardableResult
    func detach() -> Session? {
        let previous = session
        identity = UUID()
        stopLiveSync()
        backgroundWork?.cancel()
        previous?.hub.cancel()
        session = nil
        state = nil
        online = false
        serverClock = nil
        retryAfter = nil
        suggestion = nil
        routes.removeAll()
        displayed.removeAll()
        if let previous {
            Task { await previous.cache.close() }
        }
        return previous
    }

    private func clearPreferences() {
        appLock = false
        defaults.removeObject(forKey: "appLock")
        reminderMode = .inApp
        webConfirmed = nil
        refreshExecuted = nil
        refreshRequested = nil
        refreshState = "notScheduled"
        platform.cancelRefresh()
        platform.removeAll()
    }

    func logout(revoke: Bool = true) async {
        guard let previous = detach() else { return }
        let generation = identity
        try? await performLifecycle { [self] in
            defer {
                if !locked && session == nil {
                    ready = true
                }
            }
            clearPreferences()
            inboxRequested = false
            failure = revoke ? nil : HubError.unauthorized.localizedDescription
            await previous.cache.close()
            do { try vault.erase() } catch { failure = HubError.storage.localizedDescription }
            if revoke {
                let origin = previous.hub.origin
                let token = previous.identity.token
                let revokeFn = self.revokeToken
                Task.detached(priority: .utility) { [weak self] in
                    do {
                        try await revokeFn(origin, token)
                    } catch HubError.unauthorized {
                    } catch {
                        await MainActor.run {
                            guard let self, self.identity == generation, self.session == nil,
                                  !self.locked, self.failure == nil else { return }
                            self.failure = HubError.pendingRevocation.localizedDescription
                        }
                    }
                }
            }
        }
    }

    func isUnread(_ item: Message) -> Bool {
        guard item.inbound, !item.historical, let state else { return false }
        let confirmed = state.reads?.watermark(for: item.sender) ?? state.point.info.globalWatermarkID
        return item.id > max(confirmed, state.point.pending[item.sender, default: 0])
    }

    func showing(_ sender: String?, sceneID: UUID) {
        displayed[sceneID] = sender
        if sender != nil, suggestion?.sender == sender, activeScenes.contains(sceneID) { dismissSuggestion() }
    }

    func dismissSuggestion() { suggestion = nil }

    func shouldShowSuggestion(in sceneID: UUID) -> Bool {
        guard let suggestion, let state, activeScenes.last == sceneID,
              !activeScenes.contains(where: { displayed[$0] == suggestion.sender }) else { return false }
        return DeliveryPolicy.eligible(suggestion, now: serverClock?.current(), floor: state.point.floor,
                                       reads: state.reads, pending: state.point.pending)
    }

    func openRoute(sender: String, messageID: Int64?, filter: MessageQuery = MessageQuery(),
                   destination: ReaderDestination = .conversations) -> UUID {
        let id = UUID()
        if routes.count >= 16 { routes.removeAll() }
        routes[id] = (sender, messageID, filter, destination)
        return id
    }

    func consumeRoute(_ id: UUID) -> (sender: String, messageID: Int64?, filter: MessageQuery, destination: ReaderDestination)? {
        routes.removeValue(forKey: id)
    }

    func requestInbox() {
        inboxRequested = true
        if !activeScenes.isEmpty && !locked { invalidate() }
    }
}
