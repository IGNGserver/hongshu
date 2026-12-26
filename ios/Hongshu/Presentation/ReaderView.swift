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

struct ExpiryClockKey: Equatable {
    let active: Bool
    let revision: Int
    let deadline: Int64?

    @MainActor
    init(scene: ReaderScene, active: Bool, revision: Int, suggestion: Message?) {
        self.active = active
        self.revision = revision
        deadline = scene.nextCodeExpiry(after: scene.now, suggestion: suggestion)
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
                    stack
                } else {
                    split
                        .sheet(isPresented: $scene.settingsPresented) {
                            NavigationStack { SettingsView(presentedAsSheet: true) }
                        }
                }
            }
            .onChange(of: layout, initial: true) { _, layout in
                columns = layout == .triple ? .all : .doubleColumn
                compactColumn = scene.hasDetail ? .detail : .content
            }
        }
        .onChange(of: initialRoute, initial: true) { _, id in
            guard let id, let route = store.consumeRoute(id) else { return }
            scene.open(sender: route.sender, messageID: route.messageID, filter: route.filter, origin: route.destination)
        }
        .onChange(of: store.me?.aiEnabled, initial: true) { _, enabled in
            // The inbox may be off screen while Sources or Codes is visible.
            if let enabled { scene.inbox.reconcileCategory(aiEnabled: enabled) }
        }
        .onChange(of: store.openInbox) { _, request in
            if store.consumeInbox(request, in: scene.id) { scene.showInbox() }
        }
        .onChange(of: scene.visiblePeer, initial: true) { _, peer in
            compactColumn = scene.hasDetail ? .detail : .content
            store.showing(peer, sceneID: scene.id)
        }
        .onChange(of: scene.hasDetail) { _, visible in
            compactColumn = visible ? .detail : .content
        }
        .onDisappear { store.showing(nil, sceneID: scene.id) }
        .task(id: ExpiryClockKey(
            scene: scene, active: phase == .active, revision: store.revision, suggestion: store.suggestion
        )) {
            guard phase == .active else { return }
            // One clock for the whole visible scene, waking early for the nearest
            // visible code deadline and rescheduling whenever new messages arrive.
            while !Task.isCancelled {
                let current = store.now
                scene.now = current
                let deadline = scene.nextCodeExpiry(after: current, suggestion: store.suggestion)
                let delay = min(10_000, deadline.map { $0 - current } ?? 10_000)
                do {
                    try await Task.sleep(for: .milliseconds(delay))
                } catch {
                    return
                }
            }
        }
    }

    private var stack: some View {
        NavigationStack(path: Binding(get: { scene.compactPath }, set: { scene.pop(to: $0) })) {
            BrowserView(browser: scene.inbox)
                .navigationDestination(for: CompactRoute.self) { route in
                    switch route {
                    case .codes: BrowserView(browser: scene.codes)
                    case .sources: SourceList()
                    case .sourceDetail:
                        if let id = scene.selectedSource { SourceDetail(deviceID: id) }
                    case .settings: SettingsView()
                    case .inboxThread, .codeThread:
                        if let thread = (route == .codeThread ? scene.codes : scene.inbox).thread {
                            ThreadView(thread: thread)
                                .id(ObjectIdentifier(thread))
                        }
                    }
                }
        }
    }

    private var split: some View {
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            ReaderSidebar()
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

}

private struct ReaderSidebar: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene

    var body: some View {
        List {
            Section("Shortcuts") {
                ForEach(ReaderDestination.allCases, id: \.self) { item in
                    let selected = item == scene.destination && (item != .conversations || !scene.inbox.scope.filtered)
                    Button {
                        scene.navigate(to: item)
                    } label: {
                        Label(item.shortcut, systemImage: item.symbol)
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("sidebar.\(item.rawValue)")
                    .badge(item.unreadBadge(online: store.online, globalUnread: store.me?.unreadCount) ?? 0)
                }
                if store.pendingReads > 0 {
                    Text("Pending read updates · \(store.pendingReads)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if !store.sourceDevices.isEmpty {
                Section("SIM cards") {
                    ForEach(store.sourceDevices) { device in
                        DisclosureGroup {
                            SourceChoices(browser: scene.inbox, device: device)
                        } label: {
                            Label(device.name, systemImage: "rectangle.portrait")
                        }
                    }
                }
            }
            Section("Category") {
                SidebarCategories()
            }
            Section { SettingsButton(registerShortcut: false) }
        }
        .listStyle(.sidebar)
        .navigationTitle("Hongshu")
    }
}

struct SettingsButton: View {
    @Environment(ReaderScene.self) private var scene
    var registerShortcut = true

    var body: some View {
        let button = Button("Settings", systemImage: "gearshape") { scene.settingsPresented = true }
            .accessibilityIdentifier("settings.open")
        if registerShortcut {
            button.keyboardShortcut(",")
        } else {
            button
        }
    }
}
