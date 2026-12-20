import Foundation

extension ReaderStore {
    func setReminderMode(_ mode: ReminderMode) async throws {
        guard let session, let me, !locked else { throw HubError.locked }
        let generation = identity
        if mode == .local {
            notification = await platform.access(request: true)
            try ensureCurrent(generation)
            guard notification.authorized else { throw HubError.notificationDenied }
        }
        if mode != .inApp {
            let current = try await session.engine.currentIdentity()
            try ensureCurrent(generation)
            guard current.epoch == me.epoch else {
                await handle(HubError.epochChanged, generation: generation)
                throw HubError.epochChanged
            }
            if mode == .web && !current.privateWebPush { throw HubError.privatePushUnavailable }
            try await session.cache.setFloor(epoch: current.epoch, head: current.cursor)
            try ensureCurrent(generation)
        }
        reminderMode = mode
        platform.removeAll()
        dismissSuggestion()
        if mode != .web { webConfirmed = nil }
        if mode != .local {
            platform.cancelRefresh()
            refreshState = "notScheduled"
        } else {
            scheduleIfNeeded()
        }
        invalidate()
    }

    func testNotification() async throws {
        let generation = identity
        let status = await platform.access(request: false)
        try ensureCurrent(generation)
        guard reminderMode == .local, status.authorized else { throw HubError.notificationDenied }
        try await platform.post(id: UUID(), test: true)
        if generation != identity || reminderMode != .local { platform.removeAll() }
    }

    func scheduleIfNeeded() {
        guard reminderMode == .local else { return }
        do {
            try platform.scheduleRefresh()
            refreshRequested = .now
            refreshState = "scheduled"
        } catch {
            refreshState = "cannotSchedule"
        }
    }

    func beginBackgroundCheck() -> Task<Bool, Never> {
        if let backgroundWork { return backgroundWork }
        let task = Task {
            defer { self.backgroundWork = nil }
            return await self.checkInBackground()
        }
        backgroundWork = task
        return task
    }

    private func checkInBackground() async -> Bool {
        guard reminderMode == .local else { return true }
        scheduleIfNeeded()
        refreshExecuted = .now
        guard activeScenes.isEmpty, !appLock, !locked, platform.protectedDataAvailable,
              !working, !Task.isCancelled else {
            refreshState = "skipped"
            return true
        }
        let generation = identity
        do {
            if session == nil { try await restore() }
            guard let session, let me else { return true }
            notification = await platform.access(request: false)
            try ensureCurrent(generation)
            guard notification.authorized else {
                refreshState = "notificationDenied"
                return true
            }
            let info = try await session.engine.currentIdentity()
            try ensureCurrent(generation)
            guard info.epoch == me.epoch else { throw HubError.epochChanged }
            let admitted = try await session.cache.admit(info, deviceID: session.identity.deviceID)
            let result = try await session.engine.reconcile(admitted, background: true)
            try ensureCurrent(generation)
            state = result.state
            serverClock = result.clock
            revision &+= 1
            await platform.withdraw(except: result.state.point.ticket?.requestID)
            try ensureCurrent(generation)
            if let ticket = result.notify, activeScenes.isEmpty, reminderMode == .local {
                try await platform.post(id: ticket.requestID, test: false)
                if Task.isCancelled || identity != generation || !activeScenes.isEmpty || reminderMode != .local {
                    platform.removeAll()
                }
            }
            refreshState = "checked"
            return true
        } catch {
            if Task.isCancelled { return false }
            refreshState = "skipped"
            await handle(error, generation: generation)
            return false
        }
    }
}
