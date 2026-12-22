import SwiftUI

struct ThreadView: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.scenePhase) private var phase
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsWindows
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var thread: ThreadState
    @State private var retry = 0
    @State private var readTarget: Message?
    @State private var readError: String?

    init(thread: ThreadState) { self.thread = thread }

    private var rows: PagedReader { thread.rows }
    private var title: String {
        scene.title(for: thread.sender, alias: rows.items.first?.contact ?? "", store: store)
    }

    var body: some View {
        Group {
            if let selected = thread.focusedMessage {
                ScrollView {
                    VStack(spacing: 16) {
                        Text("Selected message").font(.headline)
                        bubble(selected, group: .isolated)
                        Text("This result is outside the latest page of messages.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("Show recent messages") { thread.showRecent() }
                    }
                    .padding()
                }
            } else {
                reader
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            if !thread.fullThread || rows.cached || thread.lookupFailed {
                scopeBar
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                ThreadHeader(title: title, sender: thread.sender, latest: thread.focusedMessage ?? rows.items.first)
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
                            openWindow(value: store.openRoute(sender: thread.sender, messageID: target, filter: thread.filter))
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
            guard phase == .active else {
                rows.cancel()
                return
            }
            await thread.reload(from: store)
        }
        .refreshable { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            rows.updateGrouping()
        }
        .sheet(
            isPresented: Binding(
                get: { thread.inspectID != nil },
                set: { if !$0 { thread.inspectID = nil } }
            )
        ) {
            inspectorContent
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

    @ViewBuilder private var inspectorContent: some View {
        if let id = thread.inspectID,
            let item = rows.items.first(where: { $0.id == id })
                ?? thread.focusedMessage.flatMap({ $0.id == id ? $0 : nil })
        {
            MessageInspector(item: item)
        } else {
            ContentUnavailableView("Message unavailable", systemImage: "envelope")
        }
    }

    private func reload() async {
        await store.refresh()
        retry += 1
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
                Button("View full conversation") { thread.showFullThread() }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("thread.full")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var reader: some View {
        ScrollView {
            if let error = rows.error {
                VStack {
                    Label(error, systemImage: "exclamationmark.triangle")
                    Button("Try again") { retry += 1 }
                }
                .padding()
            }
            if rows.loading {
                ProgressView("Loading messages…").padding()
            } else if rows.more {
                Button("Load earlier messages") {
                    Task { await rows.load(thread.scope, from: store, append: true) }
                }
                .frame(minHeight: 44)
            } else if rows.items.isEmpty, rows.error == nil, rows.displayed != nil {
                ContentUnavailableView("No messages in this conversation", systemImage: "bubble.left")
            }
            LazyVStack(spacing: 0) {
                ForEach(rows.items.reversed()) { item in
                    bubble(item, group: rows.grouping[item.id] ?? .isolated)
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal)
            .padding(.bottom)
        }
        .scrollPosition(id: $thread.anchor, anchor: .bottom)
        .onChange(of: thread.anchor) { _, anchor in
            if anchor == rows.items.first?.id { thread.newMessages = false }
        }
        .safeAreaInset(edge: .bottom) {
            if let message = store.suggestion, store.shouldShowSuggestion(in: scene.id) {
                ArrivalHint(item: message) {
                    scene.showInbox()
                    scene.inbox.thread = ThreadState(sender: message.sender, focusID: message.id)
                    store.dismissSuggestion()
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(.bar)
            } else if thread.newMessages {
                Button("New message", systemImage: "arrow.down") {
                    withAnimation(reduceMotion ? nil : .default) {
                        thread.anchor = rows.items.first?.id
                        thread.newMessages = false
                    }
                }
                .designSecondaryAction()
                .padding(.bottom, 6)
            }
        }
    }

    private func bubble(_ item: Message, group: MessageGrouping) -> some View {
        MessageBubble(item: item, group: group, selected: item.id == thread.focusID) {
            thread.inspectID = item.id
        }
    }
}
