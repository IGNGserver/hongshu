import SwiftUI

struct ThreadView: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.scenePhase) private var phase
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsWindows
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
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
                        bubble(selected, previous: nil)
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
        .sheet(
            isPresented: Binding(
                get: { sizeClass != .regular && thread.inspectID != nil },
                set: { if !$0 { thread.inspectID = nil } }
            )
        ) {
            inspectorContent
        }
        .inspector(
            isPresented: Binding(
                get: { sizeClass == .regular && thread.inspectID != nil },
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
            LazyVStack(spacing: 12) {
                ForEach(Array(rows.items.enumerated().reversed()), id: \.element.id) { index, item in
                    let previous = index + 1 < rows.items.count ? rows.items[index + 1] : nil
                    bubble(item, previous: previous)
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

    private func bubble(_ item: Message, previous: Message?) -> some View {
        MessageBubble(item: item, previous: previous, selected: item.id == thread.focusID) {
            thread.inspectID = item.id
        }
    }
}

private struct MessageBubble: View {
    @Environment(ReaderStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.scenePhase) private var phase
    let item: Message
    let previous: Message?
    let selected: Bool
    let inspect: () -> Void
    @State private var reveal = false

    init(item: Message, previous: Message?, selected: Bool, inspect: @escaping () -> Void) {
        self.item = item
        self.previous = previous
        self.selected = selected
        self.inspect = inspect
    }

    private var newDay: Bool {
        guard let previous else { return true }
        return !Calendar.current.isDate(item.receivedDate, inSameDayAs: previous.receivedDate)
    }

    private var differentLine: Bool {
        newDay || previous?.receiver != item.receiver || previous?.deviceID != item.deviceID
    }

    var body: some View {
        VStack(spacing: 8) {
            if newDay {
                Text(item.receivedDate, format: .dateTime.year().month().day().weekday())
                    .font(.caption.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            if differentLine {
                Label(store.sourceLabel(item), systemImage: "simcard")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            HStack {
                if item.sent { Spacer(minLength: typeSize.isAccessibilitySize ? 0 : 30) }
                bubble
                if !item.sent { Spacer(minLength: typeSize.isAccessibilitySize ? 0 : 30) }
            }
            .padding(.top, timeGap ? 12 : 0)
        }
        .frame(maxWidth: 690)
        .frame(maxWidth: .infinity, alignment: .center)
        .onChange(of: item.analysis) { reveal = false }
        .onChange(of: phase) { if phase != .active { reveal = false } }
    }

    private var timeGap: Bool {
        guard let previous, !newDay else { return false }
        return item.receivedDate.timeIntervalSince(previous.receivedDate) > 15 * 60
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 6) {
            if selected {
                Label("Selected message", systemImage: "scope")
                    .font(.footnote.weight(.semibold))
            }
            if item.containsCode {
                if reveal {
                    Text(verbatim: item.body).privacySensitive()
                    Text(verbatim: item.analysis.otp)
                        .font(.title2.monospacedDigit().weight(.medium))
                        .privacySensitive()
                }
                Button(reveal ? String(localized: "Hide verification code") : String(localized: "Reveal verification code")) {
                    reveal.toggle()
                }
                .frame(minHeight: 44)
                CodeControls(item: item)
            } else {
                Text(verbatim: item.body)
                    .textSelection(.enabled)
            }
            HStack(spacing: 6) {
                Text(item.sent ? String(localized: "Sent") : String(localized: "Received"))
                Text(item.receivedDate, style: .time).monospacedDigit()
                Button(action: inspect) {
                    Label("Message details", systemImage: "info.circle")
                        .labelStyle(.iconOnly)
                        .font(.body)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("message.info")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .accessibilityElement(children: .contain)
        .background(
            Color(uiColor: item.sent ? .systemGray5 : .secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay {
            if contrast == .increased || selected {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.primary, lineWidth: 2)
            }
        }
    }
}

private struct MessageInspector: View {
    @Environment(ReaderStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var links: [MessageLink] = []
    @State private var opening: MessageLink?
    let item: Message

    init(item: Message) { self.item = item }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Peer", value: item.sender)
                    LabeledContent("Line", value: item.receiver)
                    LabeledContent("Source", value: store.sourceName(item.deviceID))
                    LabeledContent("Message date", value: item.receivedDate.formatted(date: .long, time: .standard))
                    LabeledContent("Direction") { Text(item.sent ? String(localized: "Sent") : String(localized: "Received")) }
                    LabeledContent("Imported history") { Text(item.historical ? String(localized: "Yes") : String(localized: "No")) }
                    if let group = MessageGroup(rawValue: item.analysis.category), group != .all {
                        LabeledContent("Category", value: group.title)
                    }
                } footer: {
                    if item.sent { Text("The source phone sent this message.") }
                }
                if !item.containsCode, !links.isEmpty {
                    Section("HTTPS links") {
                        ForEach(links) { link in
                            Button {
                                opening = link
                            } label: {
                                Label(link.authority, systemImage: "arrow.up.right.square")
                            }
                        }
                    }
                }
            }
            .task(id: item.analysis) {
                opening = nil
                links = []
                guard !item.containsCode, item.body.localizedCaseInsensitiveContains("https://") else { return }
                let body = item.body
                let result = await Task.detached(priority: .utility) {
                    Self.detectLinks(in: body)
                }.value
                if !Task.isCancelled { links = result }
            }
            .confirmationDialog(
                "Open an external link?",
                isPresented: Binding(
                    get: { opening != nil },
                    set: { if !$0 { opening = nil } }
                ),
                titleVisibility: .visible, presenting: opening
            ) { link in
                Button("Open \(link.authority)") {
                    if !item.containsCode, links.contains(where: { $0.id == link.id }) { openURL(link.id) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { link in
                Text("The destination \(link.authority) will receive the full link, which may contain personal information.")
            }
            .navigationTitle("Message details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("details.close")
                }
            }
        }
    }

    private nonisolated static func detectLinks(in text: String) -> [MessageLink] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var seen = Set<URL>()
        return matches.compactMap { match in
            guard let url = match.url, seen.insert(url).inserted else { return nil }
            return MessageLink(url)
        }
    }
}
