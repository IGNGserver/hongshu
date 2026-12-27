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
    private var isCompactRoot: Bool { compact && !browser.isCodes }

    private var selectedID: Int64? {
        guard let thread = browser.thread else { return nil }
        if let target = thread.focusID { return target }
        return rows.items.first { $0.sender == thread.sender }?.id
    }

    private var primaryState: BrowserPrimaryState {
        BrowserPrimaryState.resolve(browser: browser, locked: store.locked)
    }

    var body: some View {
        let counts = browser.countRequest(
            identity: store.identity,
            revision: store.revision,
            online: store.online && phase == .active && scene.destination == browser.destination
        )
        Group {
            if browser.scope.local != nil {
                styledList
            } else {
                styledList
                    .searchable(
                        text: $browser.scope.query.q,
                        isPresented: $browser.searchPresented,
                        placement: .automatic,
                        prompt: "Search the Hub"
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        }
        .navigationTitle(browser.destination.title)
        .navigationBarTitleDisplayMode(compact && !typeSize.isAccessibilitySize ? .large : .inline)
        .toolbar {
            if isCompactRoot {
                if browser.scope.local == nil {
                    ToolbarItem(placement: .topBarLeading) {
                        MessageFilterMenu(browser: browser, compact: compact)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    moreMenu
                }
            } else {
                if browser.scope.local == nil {
                    ToolbarItem(placement: .primaryAction) {
                        MessageFilterMenu(browser: browser, compact: compact)
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    moreMenu
                }
            }
            #if compiler(>=6.2)
            if #available(iOS 26, *), compact, browser.scope.local == nil {
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
            }
            #endif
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
        .task(id: counts) {
            await browser.loadTotals(for: counts, from: store) {
                phase == .active && scene.destination == browser.destination
            }
        }
        .task(id: QueryRefresh(scope: browser.scope, revision: store.revision, retry: retry, active: phase == .active)) {
            await browser.runQuery(
                revision: store.revision,
                retry: retry,
                active: phase == .active,
                from: store
            )
        }
        .onChange(of: selectedID, initial: true) { _, id in
            if !compact { browser.highlightedID = id }
        }
        .refreshable {
            await browser.pullToRefresh(
                refreshHub: { await store.refresh() },
                currentRevision: { store.revision },
                retry: retry,
                from: store
            )
        }
    }

    private var moreMenu: some View {
        Menu {
            Section {
                if browser.isCodes {
                    Button("All conversations", systemImage: ReaderDestination.conversations.symbol) {
                        scene.showInbox()
                    }
                    .accessibilityIdentifier("destination.conversations")
                } else {
                    Button("Codes", systemImage: ReaderDestination.codes.symbol) {
                        scene.navigate(to: .codes)
                    }
                    .accessibilityIdentifier("destination.codes")
                }
                Button("Sources", systemImage: ReaderDestination.sources.symbol) {
                    scene.navigate(to: .sources)
                }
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
            }
            Section {
                SettingsButton(registerShortcut: true)
            }
        } label: {
            Label("More actions", systemImage: "ellipsis")
        }
        .tint(.primary)
        .accessibilityIdentifier("browser.more")
    }

    @ViewBuilder
    private var styledList: some View {
        if compact {
            resultList
                .listStyle(.insetGrouped)
                .listSectionSpacing(.compact)
        } else {
            resultList
                .listStyle(.plain)
        }
    }

    @ViewBuilder
    private func rowActions(_ item: Message) -> some View {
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

    private var hasHeaderSection: Bool {
        if browser.scope.local != nil { return true }
        if !browser.isCodes, browser.searchPresented || browser.scope.filtered || browser.scope.result == .messages {
            return true
        }
        if browser.hasFilters { return true }
        if showsArrivalHint { return true }
        if browser.categoryRemoved { return true }
        if rows.cached || !store.online { return true }
        switch primaryState {
        case let .updatingStale(showIndicator, _):
            return showIndicator
        case .staleFailure:
            return true
        case let .content(_, _, bannerError, _):
            return bannerError != nil
        default:
            return false
        }
    }

    private var showsArrivalHint: Bool {
        browser.destination == scene.destination
            && scene.visiblePeer == nil
            && !browser.scope.filtered
            && store.suggestion != nil
            && store.shouldShowSuggestion(in: scene.id)
    }

    private var resultList: some View {
        let state = primaryState
        let interactive = state.allowsRowInteraction
        let sources = store.sourceFormatting(for: rows.items, query: rows.displayed?.query ?? browser.scope.query)
        return ScrollViewReader { proxy in
            List(selection: $browser.highlightedID) {
                if hasHeaderSection {
                    Section {
                        controls
                        headerStatus(for: state)
                    }
                }

                switch state {
                case .locked:
                    EmptyView()
                case let .failure(message):
                    ContentUnavailableView {
                        Label("Unable to load", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(verbatim: message)
                    } actions: {
                        Button("Try again") { retry += 1 }
                            .designPrimaryAction()
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                case let .initialLoading(showIndicator, scanned):
                    if showIndicator {
                        if let scanned {
                            Section {
                                HStack(spacing: 10) {
                                    ProgressView().controlSize(.small)
                                    Text("Conversations checked · \(scanned)")
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                .frame(minHeight: 44)
                            }
                        } else {
                            Section {
                                HStack(spacing: 10) {
                                    ProgressView().controlSize(.small)
                                    Text("Loading messages…")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(minHeight: 36)
                                ForEach(0..<4, id: \.self) { _ in
                                    PlaceholderConversationRow()
                                        .listRowInsets(EdgeInsets(top: 0, leading: compact ? 8 : 12, bottom: 0, trailing: 14))
                                        .modifier(CompactGroupedRowSurface(compact: compact))
                                }
                            }
                        }
                    }
                case let .empty(kind):
                    emptyState(for: kind)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                case .updatingStale, .staleFailure, .content:
                    if !rows.items.isEmpty {
                        Section {
                            ForEach(rows.items) { item in
                                ResultRow(
                                    item: item,
                                    asMessage: rows.displayed?.result == .messages,
                                    filtered: rows.displayed?.filtered == true,
                                    sourcePrefix: sources.rowPrefix(for: item),
                                    selected: !compact && item.id == selectedID,
                                    showChevron: compact,
                                    open: { browser.select(item) }
                                )
                                .tag(item.id)
                                .listRowInsets(EdgeInsets(top: 0, leading: compact ? 8 : 12, bottom: 0, trailing: 14))
                                .modifier(CompactGroupedRowSurface(compact: compact))
                                .contextMenu {
                                    if interactive {
                                        Button("Open conversation", systemImage: "bubble.left") { browser.select(item) }
                                        rowActions(item)
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    if interactive { rowActions(item) }
                                }
                                .disabled(!interactive)
                            }

                            if case let .content(_, appending, _, appendError) = state, rows.more {
                                paginationRow(appending: appending, appendError: appendError)
                                    .modifier(CompactGroupedRowSurface(compact: compact))
                            }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onKeyPress(.return) {
                guard !browser.searchPresented, interactive,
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

    @ViewBuilder
    private func paginationRow(appending: Bool, appendError: String?) -> some View {
        if appending {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Load more")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        } else if let appendError {
            VStack(alignment: .leading, spacing: 6) {
                DesignStatusBanner(message: appendError, tone: .error)
                Button("Try again") {
                    Task { await rows.load(browser.scope, from: store, append: true) }
                }
                .frame(minHeight: 44)
            }
            .padding(.vertical, 4)
        } else {
            Button("Load more") {
                Task { await rows.load(browser.scope, from: store, append: true) }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    @ViewBuilder
    private var controls: some View {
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
                if primaryState != .empty(.noFilterMatches) {
                    Button("Clear filters") { browser.clearFilters() }
                        .accessibilityIdentifier("filters.clear")
                }
            }
        }
        if showsArrivalHint, let message = store.suggestion {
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

    @ViewBuilder
    private func headerStatus(for state: BrowserPrimaryState) -> some View {
        if browser.categoryRemoved {
            Label("This category is unavailable. Its filter was removed.", systemImage: "info.circle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        if rows.cached || !store.online {
            Label("Only cached messages are available", systemImage: "wifi.slash")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        switch state {
        case let .updatingStale(showIndicator, scanned) where showIndicator:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                if let scanned {
                    Text("Conversations checked · \(scanned)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Text("Updating results…")
                        .foregroundStyle(.secondary)
                }
            }
        case let .staleFailure(error):
            VStack(alignment: .leading, spacing: 8) {
                DesignStatusBanner(message: error, tone: .error)
                Text("Showing previous results.").font(.footnote).foregroundStyle(.secondary)
                Button("Try again") { retry += 1 }
            }
        case let .content(_, _, bannerError?, _):
            VStack(alignment: .leading, spacing: 8) {
                DesignStatusBanner(message: bannerError, tone: .error)
                Button("Try again") { retry += 1 }
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func emptyState(for kind: BrowserEmptyKind) -> some View {
        switch kind {
        case .offlineCache:
            ContentUnavailableView("No cached matches", systemImage: "wifi.slash")
        case .noLocalContactMatches:
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } actions: {
                Button("Return to inbox") { browser.reset() }
            }
        case .noFilterMatches:
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } actions: {
                Button("Clear filters") { browser.clearFilters() }
                    .accessibilityIdentifier("filters.clear")
            }
        case .noSearchMatches:
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } actions: {
                Button("Clear search") { browser.scope.query.q = "" }
            }
        case .noCodes:
            ContentUnavailableView("No codes", systemImage: "number.square")
        case .noConversations:
            ContentUnavailableView {
                Label("No conversations", systemImage: "bubble.left.and.bubble.right")
            } actions: {
                Button("Check sources") { scene.navigate(to: .sources) }
            }
        }
    }
}

private struct CompactGroupedRowSurface: ViewModifier {
    let compact: Bool

    func body(content: Content) -> some View {
        if compact {
            content.listRowBackground(Color(.secondarySystemGroupedBackground))
        } else {
            content
        }
    }
}
