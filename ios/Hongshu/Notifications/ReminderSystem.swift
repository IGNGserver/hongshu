import Foundation

struct NotificationAccess: Sendable {
    var description: String = coreText("notRequested")
    var denied = false
    var authorized = false
}

@MainActor
protocol ReaderPlatform {
    var protectedDataAvailable: Bool { get }
    func authenticate() async throws
    func copy(_ code: String, for duration: TimeInterval)
    func access(request: Bool) async -> NotificationAccess
    func scheduleRefresh() throws
    func cancelRefresh()
    func post(id: UUID, test: Bool) async throws
    func withdraw(except: UUID?) async
    func removeAll()
}
