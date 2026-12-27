import Foundation
import SwiftUI
import XCTest
@testable import Hongshu

@MainActor
private final class PlatformFixture: ReaderPlatform {
    var protectedDataAvailable = true
    var authorization = NotificationAccess(denied: true)
    var opportunities = 0
    var authentications = 0
    var notifications: [UUID] = []
    var clipboardWrites = 0

    func authenticate() async throws { authentications += 1 }
    func copy(_ code: String, for duration: TimeInterval) { clipboardWrites += 1 }
    func access(request: Bool) async -> NotificationAccess { authorization }
    func scheduleRefresh() throws { opportunities += 1 }
    func cancelRefresh() {}
    func post(id: UUID, test: Bool) async throws { notifications.append(id) }
    func withdraw(except: UUID?) async { notifications.removeAll { $0 != except } }
    func removeAll() { notifications.removeAll() }
}

@MainActor
private final class VaultFixture: CredentialVault {
    var identity: ViewerIdentity?
    let file: URL
    var attempts = 0

    init(file: URL) { self.file = file }
    func load() throws -> ViewerIdentity? {
        attempts += 1
        return identity
    }
    func save(_ identity: ViewerIdentity) throws { self.identity = identity }
    func database(for identity: ViewerIdentity) throws -> URL { file }
    func erase() throws { identity = nil }
}

final class SyncSessionTests: XCTestCase {
    @MainActor
    private func withSession(_ body: @MainActor (ReaderStore, VaultFixture, PlatformFixture, UUID) async throws -> Void)
        async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let vault = VaultFixture(file: directory.appendingPathComponent("reader.sqlite"))
        let platform = PlatformFixture()
        let store = ReaderStore(vault: vault, platform: platform, defaults: defaults)
        store.networkChanged(reachable: false, constrained: false)
        let scene = UUID()
        let identity = ViewerIdentity(installation: UUID(), origin: "https://fixture.invalid",
                                      deviceID: "viewer", token: "synthetic")
        try vault.save(identity)
        let cache = ReaderCache(file: vault.file)
        _ = try await cache.open(deviceID: "viewer")
        _ = try await cache.admit(Sample.info(head: 103), deviceID: "viewer")
        try await cache.commit(SyncPage(messages: [Sample.message(103)], cursor: 103, more: false, epoch: 7),
                               after: 0, epoch: 7, now: nil, background: false)
        await cache.close()
        await store.becameActive(scene)
        XCTAssertTrue(store.signedIn)
        XCTAssertEqual(store.cacheCount, 1)
        try await body(store, vault, platform, scene)
        let previous = store.detach()
        await previous?.cache.close()
    }

    @MainActor
    func testTwoWindowsShareOneSessionAndAuthLockFencesOldRows() async throws {
        try await withSession { store, vault, platform, scene in
            let id = store.identity
            let second = UUID()
            let query = MessageQuery(device: "source", sender: "DEMO")
            let route = store.openRoute(sender: "DEMO", messageID: 103, filter: query)
            await store.becameActive(second)
            store.openInbox = UUID()
            XCTAssertFalse(store.consumeInbox(store.openInbox, in: scene))
            XCTAssertTrue(store.consumeInbox(store.openInbox, in: second))
            XCTAssertFalse(store.consumeInbox(store.openInbox, in: second))
            XCTAssertEqual(store.consumeRoute(route)?.filter, query)
            XCTAssertNil(store.consumeRoute(route))
            XCTAssertEqual(vault.attempts, 1)
            let page = try await store.messages(query)
            let old = try XCTUnwrap(page.messages.first)
            XCTAssertTrue(page.cached)
            try await store.setAppLock(true)
            store.resignActive(scene, background: true)
            XCTAssertFalse(store.locked)
            store.resignActive(second, background: true)
            XCTAssertTrue(store.locked)
            XCTAssertNil(store.state)
            XCTAssertTrue(store.origin.isEmpty)
            await store.becameActive(second)
            XCTAssertEqual(vault.attempts, 1)
            await store.unlock()
            XCTAssertEqual(platform.authentications, 2)
            XCTAssertNotEqual(id, store.identity)
            XCTAssertTrue(store.signedIn)
            await store.handle(HubError.unauthorized, generation: id)
            XCTAssertTrue(store.signedIn, "A stale 401 must not revoke the replacement session")
            store.showing("DEMO", sceneID: second)
            do {
                try await store.markRead(old, sceneID: second)
                XCTFail("An action on a stale message crossed the lock")
            } catch HubError.staleAction {}
            do {
                try await store.copy(old, sceneID: second)
                XCTFail("Copy on stale row")
            } catch HubError.staleAction {}
            XCTAssertEqual(platform.clipboardWrites, 0)
            XCTAssertEqual(store.pendingReads, 0)
        }
    }

    @MainActor
    func testExplicitOfflineReadAndCurrentRevocationClearPrivateState() async throws {
        try await withSession { store, vault, platform, scene in
            let page = try await store.messages(MessageQuery(sender: "DEMO"))
            let message = try XCTUnwrap(page.messages.first)
            XCTAssertEqual(store.pendingReads, 0)
            XCTAssertTrue(store.isUnread(message))
            store.showing("DEMO", sceneID: scene)
            do {
                try await store.markRead(message, sceneID: UUID())
                XCTFail("Inactive scene accepted")
            } catch HubError.staleAction {}
            let thread = ThreadState(sender: message.sender)
            await thread.reload(from: store)
            XCTAssertTrue(thread.rows.cached)
            thread.jumpToLatest()
            XCTAssertEqual(thread.anchor, message.id)
            XCTAssertEqual(store.pendingReads, 0)
            XCTAssertTrue(store.isUnread(message))
            try await store.markRead(message, sceneID: scene)
            XCTAssertEqual(store.pendingReads, 1)
            XCTAssertFalse(store.isUnread(message))
            let route = store.openRoute(sender: "DEMO", messageID: 103)
            try await platform.post(id: UUID(), test: false)
            await store.handle(HubError.unauthorized, generation: store.identity)
            XCTAssertNil(vault.identity)
            XCTAssertNil(store.consumeRoute(route))
            XCTAssertEqual(store.pendingReads, 0)
            XCTAssertFalse(store.signedIn)
            XCTAssertTrue(platform.notifications.isEmpty)
        }
    }

    @MainActor
    func testNotificationDenialAndLockedOpportunityNeverOpenCredentials() async throws {
        try await withSession { store, vault, platform, scene in
            do {
                try await store.setReminderMode(.local)
                XCTFail("Permission denied")
            } catch HubError.notificationDenied {}
            XCTAssertTrue(store.signedIn)
            XCTAssertEqual(store.reminderMode, .inApp)
            XCTAssertFalse(store.canOfferWebPush)
            store.reminderMode = .local
            store.resignActive(scene, background: true)
            platform.protectedDataAvailable = false
            store.lock()
            let before = vault.attempts
            let check = await store.beginBackgroundCheck().value
            XCTAssertTrue(check)
            XCTAssertEqual(platform.opportunities, 2)
            XCTAssertTrue(platform.notifications.isEmpty)
            XCTAssertEqual(vault.attempts, before)
            XCTAssertTrue(store.locked)
        }
    }

    @MainActor
    func testUnlockedSwitcherTransitionPreservesSessionWithoutFakeLock() async throws {
        try await withSession { store, _, _, scene in
            let originalIdentity = store.identity
            XCTAssertFalse(store.appLock)
            XCTAssertFalse(store.locked)
            XCTAssertTrue(store.ready)

            // Entering app switcher (.inactive) or background without appLock keeps reader state intact.
            store.resignActive(scene, background: false)
            XCTAssertFalse(store.locked)
            XCTAssertTrue(store.ready)
            XCTAssertTrue(store.signedIn)
            XCTAssertEqual(store.identity, originalIdentity)

            store.resignActive(scene, background: true)
            XCTAssertFalse(store.locked)
            XCTAssertTrue(store.ready)
            XCTAssertTrue(store.signedIn)
            XCTAssertEqual(store.identity, originalIdentity)

            await store.becameActive(scene)
            XCTAssertFalse(store.locked)
            XCTAssertTrue(store.signedIn)
            XCTAssertEqual(store.identity, originalIdentity)
        }
    }

    @MainActor
    func testStoreKeepsLineNeutralBeforeMetadataAndAfterClearingCache() async throws {
        try await withSession { store, _, _, _ in
            let item = Sample.message(103, sim: "+12025550000")
            @MainActor func checkUnknown() {
                XCTAssertFalse(store.hasMetadata)
                XCTAssertEqual(store.sourceFormatting(for: [item]).rowPrefix(for: item), "0000")
                XCTAssertEqual(store.lineName(item.receiver, on: item.deviceID), "0000")
            }
            checkUnknown()
            let cache = try XCTUnwrap(store.session?.cache)
            let sim = SIM(deviceID: item.deviceID, phone: item.receiver, label: "Home", subscriptionID: 1)
            try await cache.saveMetadata(MetadataPage(revision: 1, epoch: 7, unchanged: false,
                                                      devices: [], sims: [sim], contacts: [:]), epoch: 7)
            store.state = try await cache.state()
            XCTAssertTrue(store.hasMetadata)
            XCTAssertTrue(store.lineName(item.receiver, on: item.deviceID).contains("Home"))
            store.online = true
            try await store.clearCache()
            checkUnknown()
        }
    }

    @MainActor
    func testVisibleCodeButtonAndMenuShareOneSuccessFeedbackOwner() async throws {
        try await withSession { store, _, _, sceneID in
            let windowScene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: windowScene)
            defer { window.isHidden = true }
            let item = Sample.message(103, analysis: Sample.code())
            let thread = CodeCopyController()
            let list = CodeCopyController()
            var requests: [DesignFeedback] = []
            let content = VStack {
                MessageBubble(item: item, group: .isolated, selected: false, copyController: thread) {}
                CodeControls(item: item, controller: list)
            }
            .environment(store)
            .environment(ReaderScene(id: sceneID))
            .environment(\.feedbackObserver) { requests.append($0) }
            window.rootViewController = UIHostingController(rootView: content)
            window.isHidden = false
            window.layoutIfNeeded()
            // Button and menu both use the same thread controller, while the
            // list owns its own feedback even with adaptive button layouts.
            for (index, controller) in [thread, thread, list].enumerated() {
                let task = try XCTUnwrap(controller.perform(operation: {}, announce: { _ in }, holdDuration: .zero))
                await task.value
                for _ in 0..<50 where requests.count <= index {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertEqual(requests, Array(repeating: .success, count: index + 1))
            }
        }
    }

    @MainActor
    func testCopyTapRejectsExpirySinceLastSceneTick() async throws {
        try await withSession { store, _, platform, sceneID in
            let controller = CodeCopyController()
            var message = Sample.message(103)
            let expiry = store.now - 1
            message.analysis = Analysis(otp: "123", expiresAt: expiry, category: "otp", manual: false,
                                        state: "complete", error: "", revision: 1)
            XCTAssertTrue(message.codeAvailable(at: expiry - 1))
            controller.perform(item: message, store: store, sceneID: sceneID)
            XCTAssertFalse(controller.copying)
            XCTAssertEqual(platform.clipboardWrites, 0)
        }
    }

    @MainActor
    func testLogoutCompletesLocalTeardownWithoutWaitingForRemoteRevocation() async throws {
        let revocation = try HubClient.revocation(origin: HubOrigin("https://fixture.invalid"))
        XCTAssertFalse(revocation.waitsForConnectivity)
        XCTAssertEqual(revocation.resourceTimeout, 5)
        revocation.cancel()

        try await withSession { store, vault, _, _ in
            let started = expectation(description: "background revocation started")
            store.revokeToken = { _, _ in
                started.fulfill()
                try await Task.sleep(for: .seconds(60))
            }

            await store.logout(revoke: true)
            XCTAssertNil(store.session)
            XCTAssertNil(vault.identity)
            XCTAssertFalse(store.working)
            XCTAssertTrue(store.ready)
            XCTAssertFalse(store.locked)
            XCTAssertEqual(
                RootWindowState.resolve(
                    locked: store.locked,
                    ready: store.ready,
                    hasSession: store.session != nil,
                    failure: store.failure,
                    delayElapsed: true
                ),
                .ready
            )
            await fulfillment(of: [started], timeout: 2)
        }
    }

    @MainActor
    func testUnlockAndBecameActiveSerializeAfterLogoutWithoutDeadlock() async throws {
        try await withSession { store, vault, _, scene in
            store.revokeToken = { _, _ in }
            let logoutTask = Task { await store.logout(revoke: true) }
            // Let logout() enter local teardown and suspend before lock() races with it.
            await Task.yield()
            store.lock()
            let unlockTask = Task { await store.unlock() }
            await logoutTask.value
            await unlockTask.value
            await store.becameActive(scene)

            XCTAssertNil(vault.identity)
            XCTAssertNil(store.session)
            XCTAssertFalse(store.working)
            XCTAssertFalse(store.locked)
            XCTAssertTrue(store.ready)
            XCTAssertNil(store.failure)
        }
    }

    @MainActor
    func testInitialRestoreSurfacesIgnoredHubErrorsInsteadOfSpinning() async throws {
        try await withSession { store, _, _, _ in
            store.ready = true
            store.failure = nil
            await store.handle(HubError.cursorReset, generation: store.identity)
            XCTAssertNil(store.failure, "Ignored errors while ready remain non-fatal")

            store.ready = false
            store.failure = nil
            await store.handle(HubError.cursorReset, generation: store.identity)
            let message = try XCTUnwrap(store.failure)
            XCTAssertEqual(
                RootWindowState.resolve(
                    locked: store.locked,
                    ready: store.ready,
                    hasSession: store.session != nil,
                    failure: store.failure,
                    delayElapsed: true
                ),
                .startupFailure(message: message)
            )
        }
    }

    @MainActor
    func testClearCacheRequestsSyncWhenReachable() async throws {
        try await withSession { store, _, _, _ in
            store.reachable = true
            store.online = true
            try await store.clearCache()
            XCTAssertFalse(store.hasMetadata)
            XCTAssertNotNil(store.worker)
            store.stopLiveSync()
        }
    }
}
