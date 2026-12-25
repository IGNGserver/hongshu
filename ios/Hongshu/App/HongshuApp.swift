import SwiftUI
import Network
import BackgroundTasks
import UserNotifications

@main
struct HongshuApp: App {
    @UIApplicationDelegateAdaptor(HubAppDelegate.self) private var delegate
    @State private var updater = Updater()

    var body: some Scene {
        WindowGroup {
            ReaderWindow(initialRoute: nil)
                .environment(delegate.store)
                .environment(updater)
        }
        WindowGroup(for: UUID.self) { $route in
            ReaderWindow(initialRoute: route)
                .environment(delegate.store)
                .environment(updater)
        }
    }
}

private struct ReaderWindow: View {
    @Environment(ReaderStore.self) private var store
    @Environment(Updater.self) private var updater
    @Environment(\.scenePhase) private var phase
    @State private var sceneID = UUID()
    @State private var showRestoreProgress = false
    let initialRoute: UUID?

    var body: some View {
        let rootState = RootWindowState.resolve(
            locked: store.locked,
            ready: store.ready,
            hasSession: store.session != nil,
            failure: store.failure,
            delayElapsed: showRestoreProgress
        )
        ZStack {
            Color(.systemGroupedBackground).ignoresSafeArea()
            switch rootState {
            case let .locked(failure):
                ContentUnavailableView {
                    Label(coreText("lockedTitle"), systemImage: "lock")
                } description: {
                    if let failure { Text(verbatim: failure) }
                } actions: {
                    Button(coreText("unlock")) { Task { await store.unlock() } }
                        .designPrimaryAction()
                        .frame(minHeight: 44)
                }
            case let .startupFailure(failure):
                ContentUnavailableView {
                    Label(coreText("appName"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: failure)
                } actions: {
                    Button(coreText("retry")) { Task { await store.refresh() } }
                        .designPrimaryAction()
                }
            case .ready:
                ReaderView(sceneID: sceneID, initialRoute: initialRoute)
                    .id(store.identity)
            case let .restoring(showIndicator):
                if showIndicator {
                    ProgressView("Opening Hongshu…")
                        .controlSize(.regular)
                }
            }
        }
        .accessibilityHidden(phase != .active)
        .preferredColorScheme(store.appearance == .system ? nil : store.appearance == .dark ? .dark : .light)
        .designEnvironment()
        .task(id: store.ready || store.locked || (store.session != nil && store.failure != nil)) {
            guard !store.ready, !store.locked, !(store.session != nil && store.failure != nil) else {
                showRestoreProgress = false
                return
            }
            showRestoreProgress = false
            try? await Task.sleep(for: .milliseconds(ReaderLoadTiming.indicatorDelayMilliseconds))
            guard !Task.isCancelled, !store.ready, !store.locked,
                  !(store.session != nil && store.failure != nil) else { return }
            showRestoreProgress = true
        }
        .onChange(of: phase, initial: true) { _, value in
            if value == .active {
                Task { @MainActor in
                    guard phase == .active else { return }
                    await store.becameActive(sceneID)
                    await updater.check(manual: false)
                }
            } else {
                store.resignActive(sceneID, background: value == .background)
            }
        }
        .onDisappear { store.resignActive(sceneID, background: false) }
        .onOpenURL { url in
            if HubOrigin.acceptsInboxLink(url) { store.requestInbox() }
        }
    }
}

@MainActor
final class HubAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    let store = ReaderStore(vault: DeviceVault(), platform: DevicePlatform())
    private let monitor = NWPathMonitor()

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        if let id = DevicePlatform.refreshID {
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] task in
                guard let self else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.startCheck(task)
            }
            if !registered { store.refreshState = "cannotSchedule" }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status != .unsatisfied
            let constrained = path.isConstrained
            Task { @MainActor in self?.store.networkChanged(reachable: reachable, constrained: constrained) }
        }
        monitor.start(queue: DispatchQueue(label: "Hongshu.network"))
        return true
    }

    private func startCheck(_ task: BGTask) {
        let work = store.beginBackgroundCheck()
        task.expirationHandler = { work.cancel() }
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            work.cancel()
        }
        Task {
            let success = await work.value
            timeout.cancel()
            task.expirationHandler = nil
            task.setTaskCompleted(success: success && !work.isCancelled)
        }
    }

    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        store.lock()
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        if !store.appLock { Task { await store.unlock() } }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            await store.requestInbox()
        }
    }
}
