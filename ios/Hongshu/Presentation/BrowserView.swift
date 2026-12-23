import SwiftUI

struct QueryRefresh: Equatable {
    let scope: SearchScope
    let revision: Int
    let retry: Int
    let active: Bool
}

struct BrowserView: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsWindows
    @Bindable var browser: BrowserState
    let compact: Bool
    @State private var retry = 0

    init(browser: BrowserState, compact: Bool = true) {
        self.browser = browser
        self.compact = compact
    }

    private var rows: PagedReader { browser.rows }
    private var selectedID: Int64? {
        guard let thread = browser.thread else { return nil }
        if let target = thread.focusID { return target }
        return rows.items.first { $0.sender == thread.sender }?.id
    }

    var body: some View {
        let counts = browser.countRequest(identity: store.identity, revision: store.revision,
                                          online: store.online && phase == .active && scene.destination == browser.destination)
        Group {
            if browser.scope.local != nil {
                resultList
            } else {
                resultList
                    .searchable(
                        text: $browser.scope.query.q,
                        isPresented: $browser.searchPresented,
                        placement: compact ? .navigationBarDrawer(displayMode: .always) : .automatic,
                        prompt: "Search the Hub"
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        }
        .navigationTitle(browser.destination.title)
        .navigationBarTitleDisplayMode(compact ? .large : .inline)
        .toolbar {
            if browser.scope.local == nil {
                ToolbarItem(placement: .primaryAction) {
                    MessageFilterMenu(browser: browser, compact: compact)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if !browser.isCodes {
                        Button("Codes", systemImage: ReaderDestination.codes.symbol) { scene.navigate(to: .codes) }
                            .accessibilityIdentifier("destination.codes")
                    }
                    Button("Sources", systemImage: ReaderDestination.sources.symbol) { scene.navigate(to: .sources) }
                        .accessibilityIdentifier("destination.sources")
                    Button("Find on Hub", systemImage: "magnifyingglass") {
                        if browser.scope.local != nil { browser.reset() }
                        browser.searchPresented = true
                    }
                    .keyboardShortcut("f")
                    if !browser.isCodes {
                        Button("Choose local contact", systemImage: "person.crop.circle") {
                            browser.pickingContact = true
                        }
                        if let number = browser.localNumber {
                            Button("Find selected contact", systemImage: "person.crop.circle.badge.checkmark") {
                                browser.pick(number)
                            }
                        }
                    }
                } label: {
                    Label("More actions", systemImage: "ellipsis.circle")
                }
                .accessibilityIdentifier("browser.more")
            }
            ToolbarItem(placement: .primaryAction) { SettingsButton() }
        }
        .sheet(isPresented: $browser.pickingContact) {
            ContactPicker { selected in
                browser.pickingContact = false
                if let selected { browser.pick(selected) } else { browser.invalidNumber = true }
            } cancelled: {
                browser.pickingContact = false
            }
        }
        .alert("Choose a complete phone number", isPresented: $browser.invalidNumber) {
            Button("OK", role: .cancel) {}
        }
        .task(id: counts) { await browser.loadTotals(for: counts, from: store) }
        .task(id: QueryRefresh(scope: browser.scope, revision: store.revision, retry: retry, active: phase == .active)) {
            guard phase == .active else {
                rows.cancel()
                return
            }
            let request = browser.scope
            if request.query.q != rows.displayed?.query.q, !request.query.q.isEmpty {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            guard request == browser.scope else { return }
            await rows.load(request, from: store)
            guard !Task.isCancelled else { return }
            if rows.groupUnavailable { browser.chooseGroup(.all) }
        }
        .onChange(of: store.me?.aiEnabled, initial: true) { _, enabled in
            let valid = MessageGroup.allowed(ai: enabled == true)
            if !valid.contains(where: { $0.rawValue == browser.scope.query.group }) {
                browser.scope.query.group = ""
                browser.thread = nil
            }
        }
        .onChange(of: selectedID, initial: true) { _, id in
            if !compact { browser.highlightedID = id }
        }
        .refreshable { await reload() }
    }

    private func reload() async {
        await store.refresh()
        retry += 1
    }

    @ViewBuilder private func rowActions(_ item: Message) -> some View {
        if store.sourceDevices.contains(where: { $0.id == item.deviceID }) {
            Button("View source", systemImage: "simcard") {
                guard browser.canOpen(item) else { return }
                scene.selectedSource = item.deviceID
                scene.destination = .sources
            }
        }
        if supportsWindows {
            Button("Open in new window", systemImage: "macwindow.badge.plus") {
                guard browser.canOpen(item), let filter = rows.displayed?.query else { return }
                openWindow(value: store.openRoute(sender: item.sender, messageID: item.id, filter: filter,
                                                 destination: browser.destination))
            }
        }
    }

    private var resultList: some View {
        ScrollViewReader { proxy in
            List(selection: $browser.highlightedID) {
                controls
                status
                if rows.items.isEmpty, !rows.loading, rows.error == nil, rows.displayed != nil {
                    emptyState
                }
                ForEach(rows.items) { item in
                    ResultRow(
                        item: item,
                        asMessage: rows.displayed?.result == .messages,
                        filtered: rows.displayed?.filtered == true,
                        selected: !compact && item.id == selectedID,
                        showChevron: compact,
                        open: { browser.select(item) }
                    )
                    .tag(item.id)
                    .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 16))
                    .contextMenu {
                        Button("Open conversation", systemImage: "bubble.left") { browser.select(item) }
                        rowActions(item)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) { rowActions(item) }
                    .disabled(rows.displayed != browser.scope.effective)
                }
                if rows.more, !rows.loading, rows.displayed == browser.scope {
                    Button("Load more") {
                        Task { await rows.load(browser.scope, from: store, append: true) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.interactively)
            .onKeyPress(.return) {
                guard !browser.searchPresented, rows.displayed == browser.scope.effective,
                    let id = browser.highlightedID,
                    let item = rows.items.first(where: { $0.id == id })
                else { return .ignored }
                browser.select(item)
                return .handled
            }
            .onAppear {
                if compact && browser.thread == nil { browser.highlightedID = nil }
                if let anchor = browser.anchor { proxy.scrollTo(anchor, anchor: .center) }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if let local = browser.scope.local {
            VStack(alignment: .leading, spacing: 6) {
                Label("Local contact", systemImage: "person.crop.circle")
                Text(verbatim: local.name.isEmpty ? local.phone : local.name).font(.headline)
                Text("Matching complete numbers on this device. Your contact stays here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Return to inbox") { browser.reset() }
            }
        } else {
            if !browser.isCodes, browser.searchPresented || browser.scope.filtered || browser.scope.result == .messages {
                resultPicker
                Text("Search terms are sent to your Hub.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if browser.hasFilters {
                ScopeLabel(query: browser.scope.query, includePeer: true)
                Button("Clear filters") { browser.clearFilters() }
                    .accessibilityIdentifier("filters.clear")
            }
        }
        if browser.destination == scene.destination, scene.visiblePeer == nil,
            !browser.scope.filtered, let message = store.suggestion,
            store.shouldShowSuggestion(in: scene.id)
        {
            ArrivalHint(item: message) {
                browser.thread = ThreadState(sender: message.sender, focusID: message.id)
                store.dismissSuggestion()
            }
        }
    }

    private var resultPicker: some View {
        Picker("Search results", selection: $browser.scope.result) {
            Text("Conversations").tag(ResultKind.conversations)
            Text("Messages").tag(ResultKind.messages)
        }
        .designChoicePicker(accessibilitySize: typeSize.isAccessibilitySize)
    }

    @ViewBuilder private var status: some View {
        if rows.cached || !store.online {
            Label("Only cached messages are available", systemImage: "wifi.slash")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        if rows.loading || (rows.displayed != browser.scope && rows.error == nil) {
            if browser.scope.local != nil {
                ProgressView("Conversations checked · \(rows.scanned)")
            } else if rows.items.isEmpty {
                ProgressView("Loading messages…")
            } else {
                ProgressView("Updating results…")
            }
        }
        if let error = rows.error {
            VStack(alignment: .leading, spacing: 8) {
                DesignStatusBanner(message: error, tone: .error)
                if !rows.items.isEmpty { Text("Showing previous results.").font(.footnote) }
                Button("Try again") { retry += 1 }
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        if rows.cached {
            ContentUnavailableView("No cached matches", systemImage: "wifi.slash")
        } else if browser.scope.local != nil || browser.scope != BrowserState.initial(browser.destination) {
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } actions: {
                if browser.scope.local != nil {
                    Button("Return to inbox") { browser.reset() }
                } else if browser.hasFilters {
                    Button("Clear filters") { browser.clearFilters() }
                } else {
                    Button("Clear search") { browser.scope.query.q = "" }
                }
            }
        } else if browser.isCodes {
            ContentUnavailableView("No codes", systemImage: "number.square")
        } else {
            ContentUnavailableView {
                Label("No conversations", systemImage: "bubble.left.and.bubble.right")
            } actions: {
                Button("Check sources") { scene.navigate(to: .sources) }
            }
        }
    }
}
