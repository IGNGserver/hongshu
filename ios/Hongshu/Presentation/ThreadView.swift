import SwiftUI

struct ThreadView: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.scenePhase) private var phase
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsWindows
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Bindable var thread: ThreadState
    @State private var retry = 0
    @State private var readTarget: Message?
    @State private var readError: String?

    init(thread: ThreadState) { self.thread = thread }

    private var rows: PagedReader { thread.rows }
    private var peer: ResolvedPeer {
        scene.resolvePeer(for: thread, store: store)
    }

    private var primaryState: ThreadPrimaryState {
        ThreadPrimaryState.resolve(thread: thread, locked: store.locked)
    }

    var body: some View {
        let state = primaryState
        Group {
            switch state {
            case .locked:
                Color.clear
            case let .focusedHit(selected):
                ScrollView {
                    VStack(spacing: 16) {
                        Text("Selected message").font(.headline)
                        let header = store.shortThreadSource(
                            for: selected,
                            previous: nil,
                            allLoaded: [selected],
                            moreEarlier: true,
                            query: thread.scope.query,
                            isolatedFocus: true
                        )
                        bubble(
                            selected,
                            group: .isolated,
                            sourceHeader: header,
                            showSentOrigin: selected.sent,
                            newlyArrived: false
                        )
                        Text("This result is outside the latest page of messages.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("Show recent messages") { thread.showRecent() }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
            case let .failure(message):
                ContentUnavailableView {
                    Label("Unable to load", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: message)
                } actions: {
                    Button("Try again") { retry += 1 }
                        .designPrimaryAction()
                }
            case let .initialLoading(showIndicator):
                ZStack {
                    Color.clear
                    if showIndicator {
                        ProgressView("Loading messages…")
                            .controlSize(.regular)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .empty:
                ContentUnavailableView("No messages in this conversation", systemImage: "bubble.left")
            case let .updatingStale(showIndicator):
                reader(
                    interactive: false,
                    showUpdating: showIndicator,
                    loadingEarlier: false,
                    bannerError: nil,
                    earlierError: nil
                )
            case let .messages(_, loadingEarlier, bannerError, earlierError):
                reader(
                    interactive: true,
                    showUpdating: false,
                    loadingEarlier: loadingEarlier,
                    bannerError: bannerError,
                    earlierError: earlierError
                )
            }
        }
        .navigationTitle(peer.title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !thread.fullThread || rows.cached || thread.lookupFailed {
                scopeBar
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                ThreadHeader(
                    peer: peer,
                    sender: thread.sender,
                    latest: rows.items.first,
                    focused: thread.focusedMessage
                )
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if thread.fullThread {
                        Button("Mark as read through this message", systemImage: "envelope.open") {
                            readTarget = thread.readBoundary
                        }
                        .disabled(!readAllowed || thread.readBoundary == nil)
                        .accessibilityIdentifier("thread.read")
                    } else {
                        Button("View full conversation", systemImage: "bubble.left.and.bubble.right") {
                            thread.showFullThread()
                        }
                    }
                    if supportsWindows {
                        Button("Open in new window", systemImage: "macwindow.badge.plus") {
                            let target = thread.focusedMessage?.id ?? thread.anchor
                            let route = store.openRoute(sender: thread.sender, messageID: target,
                                                        filter: thread.filter, destination: scene.destination)
                            openWindow(value: route)
                        }
                    }
                    Button("Refresh", systemImage: "arrow.clockwise") { retry += 1 }
                        .keyboardShortcut("r")
                } label: {
                    Label("Conversation actions", systemImage: "ellipsis.circle")
                }
                .accessibilityIdentifier("thread.actions")
            }
        }
        .task(id: QueryRefresh(scope: thread.scope, revision: store.revision, retry: retry, active: phase == .active)) {
            await thread.runQuery(
                revision: store.revision,
                retry: retry,
                active: phase == .active,
                from: store
            )
        }
        .refreshable {
            await thread.pullToRefresh(
                refreshHub: { await store.refresh() },
                currentRevision: { store.revision },
                retry: retry,
                from: store
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            rows.updateGrouping()
        }
        .confirmationDialog(
            "Update read status on every device?",
            isPresented: Binding(
                get: { readTarget != nil },
                set: { if !$0 { readTarget = nil } }
            ),
            titleVisibility: .visible, presenting: readTarget
        ) { message in
            Button("Mark as read") { markRead(message) }
            Button("Cancel", role: .cancel) {}
        } message: { message in
            Text("Mark \(message.sender) as read through \(message.receivedDate.formatted())? This includes earlier arrivals on all lines.")
        }
        .alert(
            "Read status was not updated",
            isPresented: Binding(
                get: { readError != nil }, set: { if !$0 { readError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: readError ?? "")
        }
    }

    private var readAllowed: Bool {
        phase == .active && scene.visiblePeer == thread.sender && store.me?.guardedReads == true
    }

    private func markRead(_ target: Message) {
        guard readAllowed, thread.readBoundary?.id == target.id else {
            readError = HubError.staleAction.localizedDescription
            return
        }
        Task {
            do { try await store.markRead(target, sceneID: scene.id) } catch { readError = error.localizedDescription }
        }
    }

    private var scopeBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            if rows.cached {
                Label("Only cached messages are available", systemImage: "wifi.slash")
                    .font(.footnote)
            }
            if thread.lookupFailed {
                Text("The selected message is unavailable.").font(.footnote)
                Button("Show recent messages") { thread.showRecent() }
            }
            if !thread.fullThread {
                ScopeLabel(query: thread.scope.query)
                    .fixedSize(horizontal: false, vertical: true)
                Button("View full conversation") { thread.showFullThread() }
                    .frame(minHeight: DesignMetrics.minimumHitSize)
                    .accessibilityIdentifier("thread.full")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, DesignMetrics.spacing4)
        .readerBarBackground(reduceTransparency: reduceTransparency)
    }

    private func reader(
        interactive: Bool,
        showUpdating: Bool,
        loadingEarlier: Bool,
        bannerError: String?,
        earlierError: String?
    ) -> some View {
        let chronological = Array(rows.items.reversed())
        return ScrollView {
            if let bannerError {
                VStack(spacing: 8) {
                    DesignStatusBanner(message: bannerError, tone: .error)
                    Button("Try again") { retry += 1 }
                }
                .padding()
            }
            if showUpdating {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Updating results…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 36)
            }
            if rows.more && interactive {
                earlierSlot(loading: loadingEarlier, error: earlierError)
            }
            LazyVStack(spacing: 0) {
                ForEach(Array(chronological.enumerated()), id: \.element.id) { index, item in
                    let previous = index > 0 ? chronological[index - 1] : nil
                    let group = rows.grouping[item.id] ?? .isolated
                    let sourceHeader = store.shortThreadSource(
                        for: item,
                        previous: previous,
                        allLoaded: chronological,
                        moreEarlier: rows.more,
                        query: thread.scope.query,
                        isolatedFocus: false
                    )
                    let directionChanged = previous.map { $0.direction != item.direction } ?? true
                    let showSentOrigin = item.sent && group.starts && (directionChanged || contrast == .increased)
                    bubble(
                        item,
                        group: group,
                        sourceHeader: sourceHeader,
                        showSentOrigin: showSentOrigin,
                        newlyArrived: item.id == thread.insertedAtBottom
                    )
                }
            }
            .disabled(!interactive)
            .scrollTargetLayout()
            .padding(.horizontal)
            .padding(.bottom)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollPosition(id: $thread.anchor, anchor: .bottom)
        .onChange(of: thread.anchor) { _, anchor in
            if anchor == rows.items.first?.id { thread.newMessages = false }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ThreadBottomBar(thread: thread)
        }
    }

    @ViewBuilder
    private func earlierSlot(loading: Bool, error: String?) -> some View {
        if loading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Load earlier messages")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: 44)
        } else if let error {
            VStack(spacing: 6) {
                DesignStatusBanner(message: error, tone: .error)
                Button("Try again") {
                    Task { await rows.load(thread.scope, from: store, append: true) }
                }
                .frame(minHeight: 44)
            }
            .padding(.horizontal)
        } else {
            Button("Load earlier messages") {
                Task { await rows.load(thread.scope, from: store, append: true) }
            }
            .frame(minHeight: 44)
        }
    }

    private func bubble(
        _ item: Message,
        group: MessageGrouping,
        sourceHeader: String?,
        showSentOrigin: Bool,
        newlyArrived: Bool
    ) -> some View {
        MessageBubble(
            item: item,
            group: group,
            sourceHeader: sourceHeader,
            showSentOrigin: showSentOrigin,
            selected: item.id == thread.focusID,
            newlyArrived: newlyArrived
        ) {
            thread.inspectID = item.id
        }
        // Keep the presentation tied to its source row even as new pages arrive.
        .popover(isPresented: Binding(
            get: { thread.inspectID == item.id },
            set: { if !$0 && thread.inspectID == item.id { thread.inspectID = nil } }
        )) {
            MessageInspector(item: item)
                .presentationCompactAdaptation(.sheet)
        }
        .onDisappear {
            if thread.inspectID == item.id { thread.inspectID = nil }
        }
    }
}

private extension ReaderScene {
    func resolvePeer(for thread: ThreadState, store: ReaderStore) -> ResolvedPeer {
        let alias = thread.focusedMessage?.contact ?? thread.rows.items.first(where: { !$0.contact.isEmpty })?.contact ?? ""
        return resolvePeer(sender: thread.sender, alias: alias, store: store)
    }
}
