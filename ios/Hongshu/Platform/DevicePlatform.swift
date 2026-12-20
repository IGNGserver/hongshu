import BackgroundTasks
import LocalAuthentication
import UIKit
import UserNotifications

@MainActor
struct DevicePlatform: ReaderPlatform {
    static var refreshID: String? {
        let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        guard let ids, ids.count == 1, !ids[0].isEmpty else { return nil }
        return ids[0]
    }

    var protectedDataAvailable: Bool { UIApplication.shared.isProtectedDataAvailable }
    private var center: UNUserNotificationCenter { .current() }
    private let testID = "hongshu.local-test"

    func authenticate() async throws {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            throw HubError.cannotAuthenticate
        }
        do {
            let allowed = try await context.evaluatePolicy(.deviceOwnerAuthentication,
                                                            localizedReason: coreText("authenticate"))
            guard allowed else { throw HubError.cannotAuthenticate }
        } catch {
            throw HubError.cannotAuthenticate
        }
    }

    func copy(_ code: String, for duration: TimeInterval) {
        UIPasteboard.general.setItems([["public.utf8-plain-text": code]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(duration)])
    }

    func access(request: Bool) async -> NotificationAccess {
        var settings = await center.notificationSettings()
        if request, settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert])
            settings = await center.notificationSettings()
        }
        switch settings.authorizationStatus {
        case .authorized, .ephemeral:
            let visible = settings.alertSetting == .enabled
            return NotificationAccess(description: coreText(visible ? "alertsEnabled" : "alertsHidden"),
                                      denied: !visible, authorized: visible)
        case .provisional:
            return NotificationAccess(description: coreText("quietAlerts"), authorized: true)
        case .denied:
            return NotificationAccess(description: coreText("notificationDenied"), denied: true)
        default: return NotificationAccess()
        }
    }

    func scheduleRefresh() throws {
        guard UIApplication.shared.backgroundRefreshStatus == .available, let identifier = Self.refreshID else {
            throw HubError.cannotSchedule
        }
        let task = BGAppRefreshTaskRequest(identifier: identifier)
        task.earliestBeginDate = Date().addingTimeInterval(30 * 60)
        // The scheduler replaces an earlier pending request with the same identifier.
        do { try BGTaskScheduler.shared.submit(task) } catch { throw HubError.cannotSchedule }
    }

    func cancelRefresh() {
        if let identifier = Self.refreshID {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
    }

    func post(id: UUID, test: Bool) async throws {
        let content = UNMutableNotificationContent()
        content.title = coreText("appName")
        content.body = coreText(test ? "testAlert" : "genericAlert")
        content.interruptionLevel = .active
        let trigger = test ? UNTimeIntervalNotificationTrigger(timeInterval: 8, repeats: false) : nil
        let request = UNNotificationRequest(identifier: test ? testID : id.uuidString,
                                            content: content, trigger: trigger)
        do { try await center.add(request) } catch { throw HubError.cannotSchedule }
    }

    func withdraw(except keep: UUID?) async {
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        let delivered = await center.deliveredNotifications().map(\.request.identifier)
        guard !Task.isCancelled else { return }
        center.removePendingNotificationRequests(withIdentifiers: pending.filter { $0 != testID && $0 != keep?.uuidString })
        center.removeDeliveredNotifications(withIdentifiers: delivered.filter { $0 != keep?.uuidString })
    }

    func removeAll() {
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }
}
