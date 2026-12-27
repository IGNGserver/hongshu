import Foundation

extension ReaderStore {
    func conversations(_ query: MessageQuery, cursor: String? = nil) async throws -> ReaderPage {
        try await page(query, conversations: true, cursor: cursor, before: nil)
    }

    func messages(_ query: MessageQuery, before: Int64? = nil) async throws -> ReaderPage {
        try await page(query, conversations: false, cursor: nil, before: before)
    }

    private func page(_ query: MessageQuery, conversations: Bool,
                      cursor: String?, before: Int64?) async throws -> ReaderPage {
        guard let session, let me, !locked else { throw HubError.locked }
        let generation = identity
        let page: ReaderPage
        do {
            guard online, reachable else { throw HubError.offline }
            if conversations {
                page = try await session.hub.conversations(token: session.identity.token, query: query, cursor: cursor)
            } else {
                page = try await session.hub.messages(token: session.identity.token, query: query, before: before)
            }
        } catch {
            try ensureCurrent(generation)
            let reason = (error as? HubError) ?? .invalidResponse
            await handle(reason, generation: generation)
            guard [.offline, .unavailable, .localNetwork, .rateLimited].contains(reason) else { throw reason }
            guard cursor == nil else { throw HubError.cursorReset }
            page = try await session.cache.offline(query: query, epoch: me.epoch,
                                                   conversations: conversations, before: before)
        }
        try ensureCurrent(generation)
        guard page.epoch == me.epoch else {
            await handle(HubError.epochChanged, generation: generation)
            throw HubError.epochChanged
        }
        return ReaderPage(messages: page.messages.map { $0.scoped(to: generation) },
                          more: page.more, nextCursor: page.nextCursor,
                          head: page.head, epoch: page.epoch, cached: page.cached)
    }

    func lookup(id: Int64, sender: String) async throws -> Message? {
        guard let session, let me, !locked else { throw HubError.locked }
        let generation = identity
        do {
            let row: Message?
            if online {
                row = try await session.engine.lookup(id: id, sender: sender, epoch: me.epoch)
            } else {
                row = try await session.cache.cached(id: id, epoch: me.epoch)
            }
            try ensureCurrent(generation)
            return row?.sender == sender ? row?.scoped(to: generation) : nil
        } catch {
            await handle(error, generation: generation)
            throw error
        }
    }

    func counts(_ query: MessageQuery) async throws -> [String: Int64] {
        guard let session, !locked, online else { throw HubError.offline }
        let generation = identity
        do {
            let result = try await session.hub.counts(token: session.identity.token, query: query)
            try ensureCurrent(generation)
            return result
        } catch {
            await handle(error, generation: generation)
            throw error
        }
    }

    func copy(_ message: Message, sceneID: UUID) async throws {
        try await copy(message, sceneID: sceneID, textOnly: false)
    }

    func copy(_ message: Message, sceneID: UUID, textOnly: Bool) async throws {
        guard let session, let me, message.scope == identity else { throw HubError.staleAction }
        let generation = identity
        try ensureCurrent(generation, sceneID: sceneID)
        guard online else { throw HubError.offline }
        do {
            let clock = try await session.engine.clock()
            try ensureCurrent(generation, sceneID: sceneID)
            guard let current = try await session.engine.lookup(id: message.id, sender: message.sender,
                                                                 epoch: me.epoch),
                  let time = clock?.current() else { throw HubError.staleCode }
            try ensureCurrent(generation, sceneID: sceneID)
            if textOnly {
                guard displayed[sceneID] == message.sender,
                      message.id == current.id, message.sender == current.sender,
                      current.direction == message.direction, current.body == message.body,
                      current.analysis == message.analysis, !message.containsCode, !current.containsCode
                else { throw HubError.staleAction }
                platform.copy(current.body, for: 60)
            } else {
                let duration = try DeliveryPolicy.clipboardDuration(displayed: message, current: current, now: time)
                platform.copy(current.analysis.otp, for: duration)
            }
        } catch {
            if error as? HubError == .staleCode { revision &+= 1 }
            await handle(error, generation: generation)
            throw error
        }
    }

    func markRead(_ message: Message, sceneID: UUID) async throws {
        guard let session, let me, message.scope == identity, message.sender == displayed[sceneID],
              message.id > 0 else { throw HubError.staleAction }
        guard me.guardedReads else { throw HubError.readUnavailable }
        let generation = identity
        try ensureCurrent(generation, sceneID: sceneID)
        let intent = ReadIntent(sender: message.sender, messageID: message.id, expectedEpoch: me.epoch)
        try await session.cache.enqueue(intent)
        let snapshot = try await session.cache.state()
        try ensureCurrent(generation)
        state = snapshot
        if suggestion?.sender == message.sender && (suggestion?.id ?? 0) <= message.id {
            dismissSuggestion()
        }
        invalidate()
    }

    func clearCache() async throws {
        guard let session, let me else { throw HubError.locked }
        let generation = identity
        try await session.cache.clearCache(epoch: me.epoch)
        let snapshot = try await session.cache.state()
        try ensureCurrent(generation)
        state = snapshot
        suggestion = nil
        platform.removeAll()
        revision &+= 1
        invalidate()
    }
}
