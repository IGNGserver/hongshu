import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension ReaderStore {
    func networkChanged(reachable: Bool, constrained: Bool) {
        let resumed = !self.reachable || (self.constrained && !constrained)
        self.reachable = reachable
        self.constrained = constrained
        if !reachable {
            stopLiveSync()
            online = false
            failure = (signedIn || (session != nil && !ready && !locked))
                ? HubError.offline.localizedDescription : nil
        } else if resumed {
            startLiveSync()
        }
    }

    func startLiveSync() {
        guard let session, !locked, !activeScenes.isEmpty else { return }
        guard reachable else {
            if !ready, failure == nil { failure = HubError.offline.localizedDescription }
            return
        }
        invalidate()
        if stream == nil {
            stream = Task { await self.receiveChanges(session) }
        }
        if poller == nil {
            poller = Task {
                while !Task.isCancelled {
                    let delay = self.connected || self.constrained ? 60 : 35
                    do { try await Task.sleep(for: .seconds(delay)) } catch { break }
                    self.invalidate()
                }
            }
        }
    }

    func stopLiveSync() {
        stream?.cancel()
        stream = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        connected = false
        poller?.cancel()
        poller = nil
        worker?.cancel()
        worker = nil
        dirty = false
        syncing = false
        forceCatchUp = false
    }

    private func receiveChanges(_ current: Session) async {
        var backoff = 1.0
        while !Task.isCancelled {
            do {
                let task = try current.hub.socket(token: current.identity.token)
                socket = task
                task.resume()
                while !Task.isCancelled {
                    let packet = try await task.receive()
                    try Task.checkCancellation()
                    let data: Data
                    switch packet {
                    case let .data(bytes): data = bytes
                    case let .string(string): data = Data(string.utf8)
                    @unknown default: continue
                    }
                    struct Hint: Decodable { let type: String }
                    guard (try? JSONDecoder().decode(Hint.self, from: data))?.type == "changed" else { continue }
                    connected = true
                    backoff = 1
                    // Even identical frames can invalidate metadata or read state.
                    invalidate()
                }
            } catch {
                if Task.isCancelled { return }
                connected = false
                socket?.cancel(with: .goingAway, reason: nil)
                socket = nil
                // Only an authenticated HTTP 401 can revoke this local session.
                invalidate()
                let seconds = Double.random(in: backoff...min(30, backoff * 1.5))
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                backoff = min(30, backoff * 2)
            }
        }
    }

    func refresh() async {
        forceCatchUp = true
        invalidate()
        await worker?.value
    }

    func invalidate() {
        guard session != nil, !activeScenes.isEmpty, !locked else { return }
        guard reachable else {
            if !ready { failure = HubError.offline.localizedDescription }
            return
        }
        dirty = true
        guard worker == nil else { return }
        worker = Task { await self.reconcileForeground() }
    }

    private func reconcileForeground() async {
        syncing = true
        defer {
            if !Task.isCancelled {
                syncing = false
                worker = nil
                if dirty { invalidate() }
            }
        }
        while dirty, !Task.isCancelled, !activeScenes.isEmpty, !locked, let session {
            dirty = false
            if let retryAfter, retryAfter > Date() {
                do { try await Task.sleep(for: .seconds(max(0, retryAfter.timeIntervalSinceNow))) } catch { return }
            }
            let generation = identity
            do {
                let info = try await session.engine.currentIdentity()
                try ensureCurrent(generation)
                if let me, me.epoch != info.epoch {
                    await resetEpoch(session, generation: generation)
                    continue
                }
                let oldState = state
                let wasOffline = !online
                let admitted = try await session.cache.admit(info, deviceID: session.identity.deviceID)
                try ensureCurrent(generation)
                state = admitted
                online = true
                ready = true
                if info != oldState?.point.info || wasOffline { revision &+= 1 }
                if inboxRequested {
                    inboxRequested = false
                    openInbox = UUID()
                }
                if reminderMode == .web, !info.privateWebPush {
                    reminderMode = .inApp
                    webConfirmed = nil
                }
                let result = try await session.engine.reconcile(admitted, background: false,
                                                              constrained: constrained && !forceCatchUp)
                try ensureCurrent(generation)
                state = result.state
                serverClock = result.clock
                retryAfter = nil
                failure = nil
                if oldState?.reads != result.state.reads ||
                    oldState?.metadata?.revision != result.state.metadata?.revision ||
                    oldState?.point.pending != result.state.point.pending {
                    revision &+= 1
                }
                if let next = result.suggestion {
                    let visible = activeScenes.contains { displayed[$0] == next.sender }
                    suggestion = visible ? nil : next.scoped(to: identity)
                } else if let last = suggestion {
                    let latest = try await session.cache.cached(id: last.id, epoch: info.epoch)
                    try ensureCurrent(generation)
                    if let latest, DeliveryPolicy.eligible(latest, now: serverClock?.current(),
                                                          floor: result.state.point.floor, reads: result.state.reads,
                                                          pending: result.state.point.pending) {
                        suggestion = latest.scoped(to: identity)
                    } else { suggestion = nil }
                }
                await platform.withdraw(except: result.state.point.ticket?.requestID)
                try ensureCurrent(generation)
                if result.more {
                    // Pace archive catch-up and check for current state between small batches.
                    dirty = true
                    try await Task.sleep(for: .milliseconds(300))
                } else {
                    forceCatchUp = false
                }
            } catch {
                if Task.isCancelled || generation != identity { return }
                await handle(error, generation: generation)
                if error as? HubError == .epochChanged { continue }
                return
            }
        }
    }

    func handle(_ error: Error, generation: UUID) async {
        guard identity == generation, !Task.isCancelled else { return }
        let reason = (error as? HubError) ?? .invalidResponse
        switch reason {
        case .unauthorized, .unsupportedViewer:
            await logout(revoke: false)
        case .epochChanged:
            if let session { await resetEpoch(session, generation: generation) }
        case .cursorReset, .aiDisabled, .staleAction, .staleCode, .expired:
            if !ready {
                failure = reason.localizedDescription
            }
        default:
            if reason.retryable || [.trust, .localNetwork].contains(reason) {
                online = false
                if [.rateLimited, .unavailable, .readReset].contains(reason) {
                    retryAfter = Date().addingTimeInterval(.random(in: 5...15))
                }
            }
            failure = reason.localizedDescription
        }
    }

    private func resetEpoch(_ session: Session, generation: UUID) async {
        guard generation == identity else { return }
        // Hide the old epoch before awaiting the wipe. Let a new /me choose the epoch.
        identity = UUID()
        let next = identity
        ready = false
        state = nil
        suggestion = nil
        displayed.removeAll()
        routes.removeAll()
        serverClock = nil
        online = false
        platform.removeAll()
        do {
            try await session.cache.discard()
            guard next == identity else { return }
            invalidate()
        } catch {
            if next == identity {
                failure = HubError.storage.localizedDescription
                lock()
            }
        }
    }
}
