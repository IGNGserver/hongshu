import Foundation

struct ViewerIdentity: Codable, Sendable {
    let installation: UUID
    let origin: String
    let deviceID: String
    let token: String
}

struct Session: Sendable {
    let identity: ViewerIdentity
    let hub: HubClient
    let cache: ReaderCache
    var engine: SyncEngine {
        SyncEngine(hub: hub, token: identity.token, deviceID: identity.deviceID, cache: cache)
    }
}

@MainActor
protocol CredentialVault {
    func load() throws -> ViewerIdentity?
    func save(_ identity: ViewerIdentity) throws
    func database(for identity: ViewerIdentity) throws -> URL
    func erase() throws
}
