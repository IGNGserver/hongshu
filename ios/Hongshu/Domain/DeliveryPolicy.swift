import Foundation

extension Date {
    var milliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded(.down)) }
}

struct ServerClock: Sendable {
    private let estimate: Int64
    private let sampled: Date

    init?(serverTime: Int64, started: Date, ended: Date) {
        let elapsed = ended.milliseconds - started.milliseconds
        guard serverTime > 0, serverTime < Int64.max - 1_000_000, (0...5000).contains(elapsed) else {
            return nil
        }
        estimate = serverTime + elapsed / 2
        sampled = ended
    }

    func current(at date: Date = .now) -> Int64? {
        let elapsed = date.milliseconds - sampled.milliseconds
        guard (0...300_000).contains(elapsed) else { return nil }
        return estimate + elapsed
    }
}

enum DeliveryPolicy {
    static func eligible(_ message: Message, now: Int64?, floor: Int64, reads: ReadSnapshot?,
                         pending: [String: Int64]) -> Bool {
        guard let now, let reads, message.id <= reads.head,
              message.id > max(floor, reads.watermark(for: message.sender)),
              message.id > pending[message.sender, default: 0],
              message.inbound, !message.historical, message.timestamp > 0,
              now >= message.timestamp, now - message.timestamp < 600_000 else { return false }
        return message.analysis.expiresAt == 0 || message.analysis.expiresAt > now
    }

    // Run after an exact one-row probe. A changed revision requires a second, intentional tap.
    static func clipboardDuration(displayed: Message, current: Message, now: Int64) throws -> TimeInterval {
        guard displayed.id == current.id, displayed.sender == current.sender,
              displayed.inbound, current.inbound, displayed.analysis == current.analysis,
              !current.analysis.otp.isEmpty else { throw HubError.staleCode }
        let expiry = current.analysis.expiresAt
        guard expiry == 0 || expiry > now else { throw HubError.expired }
        return expiry == 0 ? 60 : min(60, Double(expiry - now) / 1000)
    }
}

struct AlertTicket: Codable, Sendable, Equatable {
    let requestID: UUID
    let messageID: Int64
}
