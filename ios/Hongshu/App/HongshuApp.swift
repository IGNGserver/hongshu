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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sceneID = UUID()
    let initialRoute: UUID?

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            if store.locked {
                ContentUnavailableView {
                    Label(coreText("lockedTitle"), systemImage: "lock")
                } description: {
                    if let failure = store.failure { Text(verbatim: failure) }
                } actions: {
                    Button(coreText("unlock")) { Task { await store.unlock() } }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                }
            } else if !store.ready, let failure = store.failure, store.session != nil {
                ContentUnavailableView {
                    Label(coreText("appName"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: failure)
                } actions: {
                    Button(coreText("retry")) { Task { await store.refresh() } }
                        .buttonStyle(.borderedProminent)
                }
            } else if store.ready {
                ReaderView(sceneID: sceneID, initialRoute: initialRoute)
                    .id(store.identity)
                    .privacySensitive()
            } else {
                ProgressView()
            }
        }
        .opacity(phase == .active ? 1 : 0)
        .accessibilityHidden(phase != .active)
        .background(WindowShield())
        .preferredColorScheme(store.appearance == .system ? nil : store.appearance == .dark ? .dark : .light)
        .designEnvironment(defaultAccent: .purple)
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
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

// A sheet may have a separate presentation host above the SwiftUI root. Obscure
// the whole scene window before the system takes an app-switcher snapshot.
private struct WindowShield: UIViewRepresentable {
    func makeUIView(context: Context) -> ShieldAnchor { ShieldAnchor() }
    func updateUIView(_ uiView: ShieldAnchor, context: Context) {}

    final class ShieldAnchor: UIView {
        private let cover = UIView()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            cover.removeFromSuperview()
            guard let scene = window?.windowScene else { return }
            center.addObserver(self, selector: #selector(obscure),
                               name: UIScene.willDeactivateNotification, object: scene)
            center.addObserver(self, selector: #selector(reveal),
                               name: UIScene.didActivateNotification, object: scene)
            if scene.activationState != .foregroundActive { obscure() }
        }

        @objc private func obscure() {
            guard let window else { return }
            cover.frame = window.bounds
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            cover.backgroundColor = .systemBackground
            cover.accessibilityViewIsModal = true
            window.addSubview(cover)
        }

        @objc private func reveal() { cover.removeFromSuperview() }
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
