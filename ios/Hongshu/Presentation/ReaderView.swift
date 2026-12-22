import SwiftUI

struct ReaderView: View {
    @Environment(ReaderStore.self) private var store
    @State private var scene: ReaderScene
    let initialRoute: UUID?

    init(sceneID: UUID, initialRoute: UUID?) {
        self.initialRoute = initialRoute
        self.scene = ReaderScene(id: sceneID)
    }

    var body: some View {
        if store.signedIn {
            Workspace(scene: scene, initialRoute: initialRoute)
                .environment(scene)
        } else {
            ConnectionView()
        }
    }
}

private struct Workspace: View {
    @Environment(ReaderStore.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @Bindable var scene: ReaderScene
    let initialRoute: UUID?
    @State private var columns = NavigationSplitViewVisibility.automatic
    @State private var compactColumn = NavigationSplitViewColumn.content

    init(scene: ReaderScene, initialRoute: UUID?) {
        self.scene = scene
        self.initialRoute = initialRoute
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = ReaderLayout.resolve(
                width: geometry.size.width,
                compact: sizeClass == .compact,
                accessibility: typeSize.isAccessibilitySize
            )
            Group {
                if layout == .compact {
                    tabs
                } else {
                    split
                }
            }
            .onChange(of: layout, initial: true) { _, layout in
                columns = layout == .triple ? .all : .doubleColumn
                compactColumn = scene.hasDetail ? .detail : .content
            }
        }
        .sheet(isPresented: $scene.settingsPresented) { SettingsView() }
        .onChange(of: initialRoute, initial: true) { _, id in
            guard let id, let route = store.consumeRoute(id) else { return }
            scene.open(sender: route.sender, messageID: route.messageID, filter: route.filter)
        }
        .onChange(of: store.openInbox) { scene.showInbox() }
        .onChange(of: scene.visiblePeer, initial: true) { _, peer in
            compactColumn = scene.hasDetail ? .detail : .content
            store.showing(peer, sceneID: scene.id)
        }
        .onChange(of: scene.hasDetail) { _, visible in
            compactColumn = visible ? .detail : .content
        }
        .onDisappear { store.showing(nil, sceneID: scene.id) }
        .task(id: phase) {
            guard phase == .active else { return }
            // One clock for the whole visible scene. Copy rechecks the exact
            // expiry and current classification before touching the pasteboard.
            while !Task.isCancelled {
                scene.now = store.now
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private var tabs: some View {
        TabView(selection: $scene.destination) {
            browserStack(scene.inbox)
                .tabItem { destinationLabel(.conversations) }
                .badge(Int(clamping: store.me?.unreadCount ?? 0))
                .tag(ReaderDestination.conversations)
            browserStack(scene.codes)
                .tabItem { destinationLabel(.codes) }
                .tag(ReaderDestination.codes)
            NavigationStack {
                SourceList()
                    .navigationDestination(
                        isPresented: Binding(
                            get: { scene.selectedSource != nil },
                            set: { if !$0 { scene.selectedSource = nil } }
                        )
                    ) {
                        if let id = scene.selectedSource { SourceDetail(deviceID: id) }
                    }
            }
            .tabItem { destinationLabel(.sources) }
            .tag(ReaderDestination.sources)
        }
    }

    private func browserStack(_ browser: BrowserState) -> some View {
        NavigationStack {
            BrowserView(browser: browser)
                .navigationDestination(
                    isPresented: Binding(
                        get: { browser.thread != nil },
                        set: { if !$0 { browser.thread = nil } }
                    )
                ) {
                    if let thread = browser.thread {
                        ThreadView(thread: thread)
                            .id(ObjectIdentifier(thread))
                    }
                }
        }
    }

    private var split: some View {
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            List(
                selection: Binding<ReaderDestination?>(
                    get: { scene.destination },
                    set: { if let destination = $0 { scene.destination = destination } }
                )
            ) {
                ForEach(ReaderDestination.allCases, id: \.self) { destination in
                    NavigationLink(value: destination) { destinationLabel(destination) }
                        .badge(destination == .conversations ? Int(clamping: store.me?.unreadCount ?? 0) : 0)
                }
                if !store.sourceDevices.isEmpty {
                    Section("Filter by source") {
                        ForEach(store.sourceDevices) { device in
                            Button {
                                scene.showSource(device.id)
                            } label: {
                                Label(device.name, systemImage: "simcard")
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("Hongshu")
            .navigationSplitViewColumnWidth(min: 190, ideal: typeSize.isAccessibilitySize ? 280 : 230, max: 330)
        } content: {
            Group {
                switch scene.destination {
                case .conversations: BrowserView(browser: scene.inbox, compact: false)
                case .codes: BrowserView(browser: scene.codes, compact: false)
                case .sources: SourceList()
                }
            }
            .navigationSplitViewColumnWidth(min: typeSize.isAccessibilitySize ? 400 : 310,
                                           ideal: typeSize.isAccessibilitySize ? 420 : 355, max: 530)
        } detail: {
            NavigationStack {
                if scene.destination == .sources {
                    if let id = scene.selectedSource {
                        SourceDetail(deviceID: id)
                    } else {
                        ContentUnavailableView("Select a source", systemImage: "rectangle.portrait")
                    }
                } else if let thread = (scene.destination == .codes ? scene.codes : scene.inbox).thread {
                    ThreadView(thread: thread)
                        .id(ObjectIdentifier(thread))
                } else {
                    ContentUnavailableView("Select a conversation", systemImage: "bubble.left.and.bubble.right")
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private func destinationLabel(_ item: ReaderDestination) -> some View {
        Label(item.title, systemImage: item.symbol)
            .accessibilityIdentifier("destination.\(item.rawValue)")
    }
}

struct SettingsButton: View {
    @Environment(ReaderScene.self) private var scene

    var body: some View {
        Button("Settings", systemImage: "gearshape") { scene.settingsPresented = true }
            .accessibilityIdentifier("settings.open")
            .keyboardShortcut(",")
    }
}
