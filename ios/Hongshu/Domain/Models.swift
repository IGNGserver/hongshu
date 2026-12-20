import Foundation

struct Device: Identifiable, Codable, Hashable, Sendable {
    let id, name, kind: String
    let admin, upload, notify, revoked: Bool
    let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, name, kind, admin, upload, notify, revoked
        case createdAt = "created_at"
    }

    var isViewer: Bool {
        !id.isEmpty && kind == "ios" && !admin && !upload && !notify && !revoked
    }
}

struct SIM: Codable, Hashable, Sendable {
    let deviceID, phone, label: String
    let subscriptionID: Int64

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id", phone, label, subscriptionID = "subscription_id"
    }
}

struct HubInfo: Codable, Equatable, Sendable {
    let device: Device
    let cursor, epoch: Int64
    let title, version: String
    let vapidPublicKey: String
    let aiEnabled: Bool
    let analysisRevision, metadataRevision, globalWatermarkID, unreadCount: Int64
    let features: [String]
    let pushPreviewMode: String?

    enum CodingKeys: String, CodingKey {
        case device, cursor, epoch, title, version, features
        case aiEnabled = "ai_enabled", analysisRevision = "analysis_revision"
        case metadataRevision = "metadata_revision", globalWatermarkID = "global_watermark_id"
        case unreadCount = "unread_count", vapidPublicKey = "vapid_public_key"
        case pushPreviewMode = "push_preview_mode"
    }

    func validate(deviceID: String) throws {
        guard device.isViewer, device.id == deviceID, features.contains("ios_viewer") else {
            throw HubError.unsupportedViewer
        }
        guard epoch > 0, [cursor, analysisRevision, metadataRevision, globalWatermarkID, unreadCount]
            .allSatisfy({ $0 >= 0 }) else { throw HubError.invalidResponse }
    }

    var guardedReads: Bool { features.contains("read_expected_epoch") }
    var privateWebPush: Bool { pushPreviewMode == "generic" && !vapidPublicKey.isEmpty }
}

struct Analysis: Codable, Hashable, Sendable {
    let otp: String
    let expiresAt: Int64
    let category: String
    let manual: Bool
    let state, error: String
    let revision: Int64

    enum CodingKeys: String, CodingKey {
        case otp, expiresAt = "expires_at", category, manual, state, error, revision
    }

    static let unknown = Analysis(otp: "", expiresAt: 0, category: "", manual: false,
                                  state: "", error: "", revision: 0)
}

struct Message: Identifiable, Codable, Hashable, Sendable {
    let id: Int64
    let deviceID, receiver, sender, body: String
    let timestamp, subscriptionID: Int64
    var contact: String
    let historical: Bool
    let direction: String
    var analysis: Analysis
    var unreadCount: Int64?
    // A key for actions in this unlocked session only. Never sent to the Hub or persisted.
    var scope: UUID?

    enum CodingKeys: String, CodingKey {
        case id, deviceID = "device_id", receiver, sender, body, timestamp
        case subscriptionID = "subscription_id", contact, historical, direction, analysis
        case unreadCount = "unread_count"
    }

    var inbound: Bool { direction == "in" }

    func scoped(to identity: UUID) -> Message {
        var result = self
        result.scope = identity
        return result
    }

    func validate() throws {
        guard id > 0, timestamp >= 0, !sender.isEmpty, inbound || direction == "out",
              analysis.revision >= 0, analysis.expiresAt >= 0 else { throw HubError.invalidResponse }
    }
}

struct MessageQuery: Hashable, Sendable {
    var q = ""
    var sim = ""
    var device = ""
    var sender = ""
    var group = ""

    var parameters: [String: String] {
        ["q": q, "sim": sim, "device": device, "sender": sender, "group": group]
            .filter { !$0.value.isEmpty }
    }

    // Only applied to the explicitly labelled, incomplete offline cache.
    func matches(_ message: Message, aiEnabled: Bool) -> Bool {
        guard (sender.isEmpty || sender == message.sender),
              (sim.isEmpty || sim == message.receiver),
              (device.isEmpty || device == message.deviceID),
              q.isEmpty || [message.sender, message.contact, message.body]
                .contains(where: { $0.localizedCaseInsensitiveContains(q) }) else { return false }
        let result = message.analysis
        let final = (result.manual || (aiEnabled && result.state == "complete")) && !result.category.isEmpty
        let effective = final ? result.category : (result.otp.isEmpty ? "pending" : "otp")
        switch group {
        case "", "all": return true
        case "other": return effective != "otp"
        case "otp": return effective == group
        default: return aiEnabled && effective == group
        }
    }
}

struct ReaderPage: Sendable {
    let messages: [Message]
    let more: Bool
    let nextCursor: String?
    let head: Int64?
    let epoch: Int64
    let cached: Bool
}

struct SyncPage: Decodable, Sendable {
    let messages: [Message]
    let cursor: Int64
    let more: Bool
    let epoch: Int64

    func validate(after: Int64, epoch expected: Int64) throws {
        guard epoch == expected else { throw HubError.epochChanged }
        var previous = after
        for row in messages {
            try row.validate()
            guard row.id > previous else { throw HubError.invalidResponse }
            previous = row.id
        }
        guard cursor == previous, !more || cursor > after else { throw HubError.invalidResponse }
    }
}

struct AnalysisPage: Decodable, Sendable {
    struct Item: Decodable, Sendable {
        let id: Int64
        let analysis: Analysis
    }
    let items: [Item]
    let cursor: Int64
    let more: Bool
    let epoch: Int64
}

struct MetadataPage: Decodable, Sendable {
    let revision, epoch: Int64
    let unchanged: Bool
    let devices: [Device]?
    let sims: [SIM]?
    let contacts: [String: String]?
}

struct Metadata: Codable, Equatable, Sendable {
    let revision: Int64
    let devices: [Device]
    let sims: [SIM]
    let contacts: [String: String]

    init(_ page: MetadataPage) throws {
        guard !page.unchanged, page.revision >= 0,
              let devices = page.devices, let sims = page.sims, let contacts = page.contacts else {
            throw HubError.invalidResponse
        }
        self.revision = page.revision
        self.devices = devices
        self.sims = sims
        self.contacts = contacts
    }
}

struct ReadPage: Decodable, Sendable {
    struct Item: Decodable, Sendable {
        let sender: String
        let messageID: Int64
        enum CodingKeys: String, CodingKey { case sender, messageID = "message_id" }
    }
    let items: [Item]
    let globalWatermarkID, revision, head, epoch: Int64
    let more: Bool
    let next: String

    enum CodingKeys: String, CodingKey {
        case items, globalWatermarkID = "global_watermark_id", revision, head, epoch, more, next
    }
}

struct ReadSnapshot: Codable, Equatable, Sendable {
    let revision, head, global: Int64
    var senders: [String: Int64]

    func watermark(for sender: String) -> Int64 {
        max(global, senders[sender, default: 0])
    }
}

struct ReadIntent: Equatable, Encodable, Sendable {
    let sender: String
    let messageID, expectedEpoch: Int64

    enum CodingKeys: String, CodingKey {
        case sender, messageID = "message_id", expectedEpoch = "expected_epoch"
    }
}

struct ReadReceipt: Decodable, Sendable {
    let ok: Bool
    let globalWatermarkID, unreadCount: Int64
    enum CodingKeys: String, CodingKey {
        case ok, globalWatermarkID = "global_watermark_id", unreadCount = "unread_count"
    }
}

enum ReminderMode: String, CaseIterable, Sendable { case inApp, local, web }
enum ReaderAppearance: String, CaseIterable, Sendable { case system, light, dark }
