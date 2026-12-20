import Foundation

struct SyncResult: Sendable {
    let state: CachedState
    let clock: ServerClock?
    let suggestion: Message?
    let notify: AlertTicket?
    let more: Bool
}

/// One bounded pass. The session owner serializes passes and cancels them on identity
/// or visibility changes. All network suspensions precede the corresponding transaction.
struct SyncEngine: Sendable {
    let hub: any SyncTransport
    let token: String
    let deviceID: String
    let cache: ReaderCache

    func currentIdentity() async throws -> HubInfo {
        let info = try await hub.me(token: token)
        try Task.checkCancellation()
        try info.validate(deviceID: deviceID)
        return info
    }

    func clock() async throws -> ServerClock? {
        let start = Date()
        let timestamp = try await hub.serverTime(token: token)
        try Task.checkCancellation()
        return ServerClock(serverTime: timestamp, started: start, ended: Date())
    }

    func lookup(id: Int64, sender: String, epoch: Int64) async throws -> Message? {
        guard id > 0, !sender.isEmpty else { return nil }
        let result = try await hub.sync(token: token, after: id - 1, limit: 1)
        try Task.checkCancellation()
        try result.validate(after: id - 1, epoch: epoch)
        guard result.messages.count == 1, let row = result.messages.first,
              row.id == id, row.sender == sender else { return nil }
        return row
    }

    func downloadReads(epoch: Int64, previous: ReadSnapshot?, background: Bool) async throws -> ReadSnapshot {
        var first = ["epoch": String(epoch), "limit": "200"]
        if let previous {
            first["since"] = String(previous.revision)
            first["head"] = String(previous.head)
        }
        var page = try await hub.reads(token: token, parameters: first)
        try Task.checkCancellation()
        guard page.epoch == epoch else { throw HubError.epochChanged }
        guard page.revision >= 0, page.head >= 0, page.globalWatermarkID >= 0 else {
            throw HubError.invalidResponse
        }
        if let previous, page.revision == previous.revision, page.head == previous.head {
            guard page.items.isEmpty, !page.more, page.globalWatermarkID == previous.global else {
                throw HubError.readReset
            }
            return previous
        }
        var result = ReadSnapshot(revision: page.revision, head: page.head,
                                  global: page.globalWatermarkID, senders: [:])
        var pageCount = 0
        while true {
            try Task.checkCancellation()
            guard page.epoch == epoch else { throw HubError.epochChanged }
            guard page.revision == result.revision, page.head == result.head,
                  page.globalWatermarkID == result.global else { throw HubError.readReset }
            for item in page.items {
                guard !item.sender.isEmpty, item.messageID >= 0, item.messageID <= result.head,
                      result.senders.updateValue(item.messageID, forKey: item.sender) == nil else {
                    throw HubError.invalidResponse
                }
            }
            pageCount += 1
            guard page.more else { return result }
            guard !page.next.isEmpty, page.next == page.items.last?.sender else {
                throw HubError.invalidResponse
            }
            guard !background || pageCount < 2 else { throw HubError.readReset }
            page = try await hub.reads(token: token, parameters: [
                "after": page.next, "limit": "200", "revision": String(result.revision),
                "head": String(result.head), "epoch": String(epoch)
            ])
        }
    }

    private func refreshReads(_ previous: ReadSnapshot?, epoch: Int64, background: Bool) async throws {
        let snapshot: ReadSnapshot
        do {
            snapshot = try await downloadReads(epoch: epoch, previous: previous, background: background)
        } catch HubError.readReset where !background {
            snapshot = try await downloadReads(epoch: epoch, previous: nil, background: false)
        }
        try Task.checkCancellation()
        try await cache.saveReads(snapshot, epoch: epoch)
    }

    private func uploadReads(_ state: CachedState) async throws {
        let point = state.point
        guard point.info.guardedReads else { return }
        for (sender, id) in point.pending.sorted(by: { $0.key < $1.key }).prefix(20) {
            try Task.checkCancellation()
            if let reads = state.reads, id <= reads.watermark(for: sender) { continue }
            let intent = ReadIntent(sender: sender, messageID: id, expectedEpoch: point.info.epoch)
            let response = try await hub.mark(token: token, intent: intent)
            guard response.ok else { throw HubError.invalidResponse }
        }
    }

    private func refreshAnalysis(info: HubInfo, cursor: Int64) async throws -> Bool {
        guard cursor != info.analysisRevision else { return false }
        var after = cursor
        for _ in 0..<3 {
            try Task.checkCancellation()
            do {
                let page = try await hub.analysis(token: token, after: after)
                try Task.checkCancellation()
                try await cache.commit(page, after: after, epoch: info.epoch)
                if !page.more { return false }
                after = page.cursor
            } catch HubError.analysisReset {
                let current = try await currentIdentity()
                guard current.epoch == info.epoch else { throw HubError.epochChanged }
                guard after > 0 else { throw HubError.invalidResponse }
                try await cache.resetAnalysis(epoch: info.epoch)
                after = 0
            }
        }
        return true
    }

    func reconcile(_ state: CachedState, background: Bool, constrained: Bool = false) async throws -> SyncResult {
        let point = state.point
        let info = point.info
        let epoch = info.epoch
        try info.validate(deviceID: deviceID)
        let time = try await clock()
        if !background {
            try await uploadReads(state)
            if state.metadata?.revision != info.metadataRevision {
                let page = try await hub.metadata(token: token, since: state.metadata?.revision ?? 0)
                try Task.checkCancellation()
                try await cache.saveMetadata(page, epoch: epoch)
            }
        }
        try await refreshReads(state.reads, epoch: epoch, background: background)
        var after = point.cursor
        var candidate: Message?
        var more = after < info.cursor
        guard after <= info.cursor else { throw HubError.epochChanged }
        // Never use a scarce refresh opportunity for initial history. On constrained
        // networks, retain interactive queries and let the user request catch-up.
        let deferHistory = after < point.floor && (background || constrained)
        if !deferHistory {
            for _ in 0..<(background ? 2 : 4) where more {
                try Task.checkCancellation()
                let page = try await hub.sync(token: token, after: after, limit: 100)
                guard page.more || page.cursor >= info.cursor else { throw HubError.invalidResponse }
                let next = try await cache.commit(page, after: after, epoch: epoch,
                                                  now: time?.current(), background: background)
                candidate = next ?? candidate
                after = page.cursor
                more = page.more
            }
        }
        if !background && !deferHistory {
            let analysisPending = try await refreshAnalysis(info: info, cursor: point.analysisCursor)
            more = more || analysisPending
        }
        try Task.checkCancellation()
        if candidate != nil {
            // A second device may have marked the sender during catch-up.
            let latest = try await cache.state()
            try await refreshReads(latest.reads, epoch: epoch, background: background)
        }
        let current = try await cache.finish(epoch: epoch, now: time?.current(), complete: !more)
        var suggestion: Message?
        var notify: AlertTicket?
        if let candidate,
           let row = try await cache.cached(id: candidate.id, epoch: epoch),
           DeliveryPolicy.eligible(row, now: time?.current(), floor: current.point.floor,
                                   reads: current.reads, pending: current.point.pending) {
            if background {
                if !more, current.point.ticket?.messageID == row.id { notify = current.point.ticket }
            } else {
                suggestion = row
            }
        }
        return SyncResult(state: current, clock: time, suggestion: suggestion,
                          notify: notify, more: more && !deferHistory)
    }
}
