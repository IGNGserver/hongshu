import Foundation

struct Checkpoint: Codable, Equatable, Sendable {
    var info: HubInfo
    var cursor: Int64 = 0
    var analysisCursor: Int64 = 0
    var floor: Int64
    var pending: [String: Int64] = [:]
    var lastSync: Date?
    // Only one generic summary is visible. A committed ticket is never replayed after a crash.
    var ticket: AlertTicket?
}

struct CachedState: Sendable {
    let point: Checkpoint
    let metadata: Metadata?
    let reads: ReadSnapshot?
    let count: Int
}

actor ReaderCache {
    private var database: SQLiteStore?
    private let file: URL

    init(file: URL) {
        self.file = file
    }

    private func connection() throws -> SQLiteStore {
        guard let database else { throw HubError.locked }
        return database
    }

    func open(deviceID: String) throws -> CachedState? {
        try Task.checkCancellation()
        let db = try SQLiteStore(url: file)
        database = db
        guard let checkpoint: Checkpoint = try db.get(.checkpoint) else { return nil }
        try checkpoint.info.validate(deviceID: deviceID)
        return try state()
    }

    func close() {
        database = nil
    }

    func state() throws -> CachedState {
        let db = try connection()
        guard let point: Checkpoint = try db.get(.checkpoint) else { throw HubError.storage }
        return CachedState(point: point, metadata: try db.get(.metadata), reads: try db.get(.reads),
                           count: Int(try db.scalar("SELECT count(*) FROM messages")))
    }

    private func checked(_ epoch: Int64) throws -> Checkpoint {
        try Task.checkCancellation()
        guard let point: Checkpoint = try connection().get(.checkpoint),
              point.info.epoch == epoch else { throw HubError.epochChanged }
        return point
    }

    /// Only a freshly authenticated /me may start a new epoch.
    func admit(_ info: HubInfo, deviceID: String) throws -> CachedState {
        try info.validate(deviceID: deviceID)
        let db = try connection()
        let previous: Checkpoint? = try db.get(.checkpoint)
        try db.transaction {
            var point = Checkpoint(info: info, floor: info.cursor)
            if var existing = previous, existing.info.epoch == info.epoch {
                guard existing.info.device.id == deviceID else { throw HubError.staleAction }
                if existing.info.aiEnabled != info.aiEnabled {
                    // Never expose cached effective codes after a policy change. Re-evaluate
                    // the retained tail through /sync without a second alert for these rows.
                    let oldest = try db.scalar("SELECT COALESCE(MIN(id),0) FROM messages")
                    if oldest > 0 { existing.cursor = min(existing.cursor, oldest - 1) }
                    existing.floor = max(existing.floor, info.cursor)
                    existing.analysisCursor = 0
                    existing.ticket = nil
                    try db.execute("DELETE FROM messages")
                }
                existing.info = info
                point = existing
            } else {
                try db.execute("DELETE FROM messages; DELETE FROM state;")
            }
            try db.put(.checkpoint, value: point)
        }
        return try state()
    }

    func discard() throws {
        let db = try connection()
        try db.transaction { try db.execute("DELETE FROM messages; DELETE FROM state;") }
    }

    func clearCache(epoch: Int64) throws {
        var point = try checked(epoch)
        let db = try connection()
        point.ticket = nil
        try db.transaction {
            try db.execute("DELETE FROM messages; DELETE FROM state WHERE key=\(SQLiteStore.Key.metadata.rawValue)")
            try db.put(.checkpoint, value: point)
        }
    }

    func setFloor(epoch: Int64, head: Int64) throws {
        var point = try checked(epoch)
        point.floor = max(point.floor, head)
        point.ticket = nil
        try connection().put(.checkpoint, value: point)
    }

    func saveMetadata(_ page: MetadataPage, epoch: Int64) throws {
        _ = try checked(epoch)
        guard page.epoch == epoch else { throw HubError.epochChanged }
        let db = try connection()
        let previous: Metadata? = try db.get(.metadata)
        if page.unchanged {
            guard page.revision == (previous?.revision ?? 0) else { throw HubError.invalidResponse }
        } else {
            let metadata = try Metadata(page)
            guard metadata.revision >= (previous?.revision ?? 0) else { throw HubError.invalidResponse }
            try db.put(.metadata, value: metadata)
        }
    }

    func enqueue(_ intent: ReadIntent) throws {
        var point = try checked(intent.expectedEpoch)
        guard point.info.guardedReads else { throw HubError.readUnavailable }
        guard intent.messageID > 0, !intent.sender.isEmpty else { throw HubError.staleAction }
        point.pending[intent.sender] = max(point.pending[intent.sender, default: 0], intent.messageID)
        try connection().put(.checkpoint, value: point)
    }

    // A read receipt is not a complete snapshot. Preserve pending targets, including
    // a higher one queued during the POST, until a coherent download confirms them.
    func saveReads(_ snapshot: ReadSnapshot, epoch: Int64) throws {
        var point = try checked(epoch)
        let db = try connection()
        point.pending = point.pending.filter { snapshot.watermark(for: $0.key) < $0.value }
        try db.transaction {
            try db.put(.reads, value: snapshot)
            try db.put(.checkpoint, value: point)
        }
    }

    @discardableResult
    func commit(_ page: SyncPage, after: Int64, epoch: Int64,
                now: Int64?, background: Bool) throws -> Message? {
        var point = try checked(epoch)
        guard point.cursor == after else { throw HubError.staleAction }
        try page.validate(after: after, epoch: epoch)
        let db = try connection()
        let reads: ReadSnapshot? = try db.get(.reads)
        var candidate: Message?
        try db.transaction {
            for var row in page.messages {
                try Task.checkCancellation()
                if let old = try db.message(id: row.id), old.analysis.revision > row.analysis.revision {
                    row.analysis = old.analysis
                }
                try db.save(row)
                if DeliveryPolicy.eligible(row, now: now, floor: point.floor, reads: reads,
                                           pending: point.pending) {
                    candidate = row
                }
            }
            try db.enforceLimits()
            if background, let candidate {
                point.ticket = AlertTicket(requestID: UUID(), messageID: candidate.id)
            }
            point.cursor = page.cursor
            try db.put(.checkpoint, value: point)
        }
        return candidate
    }

    func commit(_ page: AnalysisPage, after: Int64, epoch: Int64) throws {
        var point = try checked(epoch)
        guard page.epoch == epoch else { throw HubError.epochChanged }
        guard point.analysisCursor == after, page.cursor >= after, !page.more || page.cursor > after,
              !page.more || !page.items.isEmpty else { throw HubError.invalidResponse }
        let db = try connection()
        try db.transaction {
            for item in page.items {
                try Task.checkCancellation()
                guard item.id > 0, item.analysis.revision > after,
                      item.analysis.revision <= page.cursor, item.analysis.expiresAt >= 0 else {
                    throw HubError.invalidResponse
                }
                if var row = try db.message(id: item.id), row.analysis.revision <= item.analysis.revision {
                    row.analysis = item.analysis
                    try db.save(row)
                }
            }
            try db.enforceLimits()
            point.analysisCursor = page.cursor
            try db.put(.checkpoint, value: point)
        }
    }

    func resetAnalysis(epoch: Int64) throws {
        var point = try checked(epoch)
        point.analysisCursor = 0
        let db = try connection()
        try db.transaction {
            // A rewind can reuse lower revisions. Discard cached effective values
            // before accepting the new snapshot, even for rows absent from it.
            for var row in try db.messages() {
                row.analysis = .unknown
                try db.save(row)
            }
            try db.put(.checkpoint, value: point)
        }
    }

    func finish(epoch: Int64, now: Int64?, complete: Bool) throws -> CachedState {
        var point = try checked(epoch)
        let db = try connection()
        let reads: ReadSnapshot? = try db.get(.reads)
        if let ticket = point.ticket {
            let row = try db.message(id: ticket.messageID)
            if row.map({ DeliveryPolicy.eligible($0, now: now, floor: point.floor,
                                                 reads: reads, pending: point.pending) }) != true {
                point.ticket = nil
            }
        }
        if complete { point.lastSync = .now }
        try db.put(.checkpoint, value: point)
        return try state()
    }

    func cached(id: Int64, epoch: Int64) throws -> Message? {
        _ = try checked(epoch)
        return try connection().message(id: id)
    }

    func offline(query: MessageQuery, epoch: Int64, conversations: Bool, before: Int64?) throws -> ReaderPage {
        let point = try checked(epoch)
        let db = try connection()
        let metadata: Metadata? = try db.get(.metadata)
        let reads: ReadSnapshot? = try db.get(.reads)
        var messages = try db.messages()
        messages.sort { ($0.timestamp, $0.id) > ($1.timestamp, $1.id) }
        var unread = [String: Int64]()
        for row in messages where row.inbound && !row.historical {
            let watermark = max(reads?.watermark(for: row.sender) ?? point.info.globalWatermarkID,
                                point.pending[row.sender] ?? 0)
            if row.id > watermark { unread[row.sender, default: 0] += 1 }
        }
        var seen = Set<String>()
        var results = [Message]()
        for var row in messages {
            if let metadata { row.contact = metadata.contacts[row.sender] ?? "" }
            guard query.matches(row, aiEnabled: point.info.aiEnabled) else { continue }
            if conversations {
                guard seen.insert(row.sender).inserted else { continue }
                row.unreadCount = unread[row.sender] ?? 0
            }
            results.append(row)
        }
        if let before {
            guard let index = results.firstIndex(where: { $0.id == before }) else { throw HubError.cursorReset }
            results.removeFirst(index + 1)
        }
        // The entire local set is bounded. Never fabricate a server cursor.
        return ReaderPage(messages: results, more: false, nextCursor: nil,
                          head: nil, epoch: epoch, cached: true)
    }
}
