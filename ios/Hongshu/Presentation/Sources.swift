import SwiftUI

// Build one set of names for the displayed scope, including routes absent from the SIM inventory.
struct SourceFormatting {
    private static let maxPrefixGraphemes = 20

    private struct Line: Hashable {
        let deviceID, phone: String

        init(_ deviceID: String, _ phone: String) {
            self.deviceID = deviceID
            self.phone = phone
        }
    }

    private let names: [Line: String]
    private let pinnedLine: Bool
    private let onlyRegisteredLine: Line?
    private let singleThreadSource: Bool

    init(devices: [Device], sims: [SIM]?, allLoaded: [Message] = [], activeFilter: MessageQuery = MessageQuery()) {
        var registered = [Line: String]()
        for sim in sims ?? [] where !sim.phone.isEmpty {
            let line = Line(sim.deviceID, sim.phone)
            if registered[line] == nil { registered[line] = sim.label }
        }
        let phones = devices.filter { $0.kind == "android" && !$0.revoked }
        onlyRegisteredLine = phones.count <= 1 && registered.count == 1 ? registered.keys.first : nil
        pinnedLine = !activeFilter.device.isEmpty && !activeFilter.sim.isEmpty
        singleThreadSource = allLoaded.first.map { first in
            allLoaded.allSatisfy { MessageGrouping.sameSource(first, $0) }
        } ?? false

        var routes = Set(registered.keys)
        for item in allLoaded { routes.insert(Line(item.deviceID, item.receiver)) }
        // An unknown receiver still needs its device when several phones collect messages.
        if phones.count > 1, routes.contains(where: { $0.phone.isEmpty }) {
            for phone in phones { routes.insert(Line(phone.id, "")) }
        }
        let lines = routes.filter {
            (activeFilter.device.isEmpty || $0.deviceID == activeFilter.device)
                && (activeFilter.sim.isEmpty || $0.phone == activeFilter.sim)
        }
        names = Self.displayNames(for: Array(lines), devices: devices, registered: registered, hasMetadata: sims != nil)
    }

    private static func deviceName(_ id: String, in devices: [Device]) -> String {
        devices.first { $0.id == id }?.name ?? String(localized: "Unknown device")
    }

    private static func tailDigits(_ phone: String) -> String? {
        let digits = phone.filter { $0.isASCII && $0.isNumber }
        guard digits.count >= 4 else { return nil }
        return String(digits.suffix(4))
    }

    private static func clamp(_ text: String, limit: Int = maxPrefixGraphemes) -> String {
        guard text.count > limit else { return text }
        // Keep numbered endings visible, including when the device budget is small.
        let end = min(4, (limit - 1) / 2)
        let head = String(text.prefix(limit - end - 1)).trimmingCharacters(in: .whitespaces)
        let tail = String(text.suffix(end)).trimmingCharacters(in: .whitespaces)
        return "\(head)…\(tail)"
    }

    private static func joined(_ leading: String, _ label: String, tail: String? = nil) -> String {
        let separator = " · "
        let ending = tail.map { separator + $0 } ?? ""
        let budget = maxPrefixGraphemes - separator.count - ending.count
        // Reserve the tail first, then let the label use all but five device
        // characters. Short devices leave the rest of their space for the label.
        let line = clamp(label, limit: budget - min(5, leading.count))
        return clamp(leading, limit: budget - line.count) + separator + line + ending
    }

    static func neutralLine(_ receiver: String) -> String {
        tailDigits(receiver) ?? String(localized: "Unknown line")
    }

    private static func displayNames(
        for lines: [Line], devices: [Device], registered: [Line: String], hasMetadata: Bool
    ) -> [Line: String] {
        func label(_ line: Line) -> String {
            if let raw = registered[line] {
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? neutralLine(line.phone) : name
            }
            guard hasMetadata, !line.phone.isEmpty else { return neutralLine(line.phone) }
            if let tail = tailDigits(line.phone) { return String(localized: "Past line \(tail)") }
            return String(localized: "Past line")
        }

        // Compare the actual display strings after each shortening step.
        // A raw label can also collide with another line's generated label.
        var names = lines.map { clamp(label($0)) }
        func collisions() -> [[Int]] {
            Dictionary(grouping: lines.indices) { names[$0].lowercased() }
                .values.filter { $0.count > 1 }
        }

        var withDevice = Set<Int>()
        for group in collisions() where Set(group.map { lines[$0].deviceID }).count > 1 {
            for i in group {
                withDevice.insert(i)
                names[i] = joined(deviceName(lines[i].deviceID, in: devices), label(lines[i]))
            }
        }
        for i in collisions().joined() {
            let line = lines[i]
            guard registered[line] != nil, let tail = tailDigits(line.phone), label(line) != tail else { continue }
            names[i] = withDevice.contains(i)
                ? joined(deviceName(line.deviceID, in: devices), label(line), tail: tail)
                : joined(label(line), tail)
        }

        // Stable across metadata reordering and subscription changes. Keep
        // the phone suffix visible without exposing any additional digits.
        let ties = collisions().joined().sorted {
            (lines[$0].deviceID, lines[$0].phone) < (lines[$1].deviceID, lines[$1].phone)
        }
        var used = Set(names.map { $0.lowercased() })
        var ordinal = 0
        for i in ties {
            let base = names[i]
            repeat {
                ordinal += 1
                let suffix = " #\(ordinal)"
                names[i] = clamp(base, limit: maxPrefixGraphemes - suffix.count) + suffix
            } while !used.insert(names[i].lowercased()).inserted
        }
        return Dictionary(uniqueKeysWithValues: zip(lines, names))
    }

    func shortLine(deviceID: String, receiver: String) -> String {
        names[Line(deviceID, receiver)] ?? Self.neutralLine(receiver)
    }

    func rowPrefix(for item: Message) -> String? {
        guard !pinnedLine, onlyRegisteredLine != Line(item.deviceID, item.receiver) else { return nil }
        return shortLine(deviceID: item.deviceID, receiver: item.receiver)
    }

    func threadHeader(for item: Message, previous: Message?, moreEarlier: Bool, isolatedFocus: Bool) -> String? {
        if let previous {
            guard !MessageGrouping.sameSource(previous, item) else { return nil }
        } else {
            guard !pinnedLine else { return nil }
            if !isolatedFocus, !moreEarlier, singleThreadSource,
               onlyRegisteredLine == Line(item.deviceID, item.receiver) { return nil }
        }
        return shortLine(deviceID: item.deviceID, receiver: item.receiver)
    }
}

extension ReaderStore {
    var hasMetadata: Bool { state?.metadata != nil }
    var sourceDevices: [Device] { devices.filter { $0.kind == "android" && !$0.revoked } }

    func sourceName(_ id: String) -> String {
        devices.first { $0.id == id }?.name ?? String(localized: "Unknown device")
    }

    func lines(on id: String) -> [SIM] {
        // The Hub query identifies a line by device and phone only.
        var seen = Set<String>()
        return sims.filter { $0.deviceID == id && !$0.phone.isEmpty && seen.insert($0.phone).inserted }
            .sorted { $0.phone < $1.phone }
    }

    func lineName(_ phone: String, on id: String) -> String {
        guard !phone.isEmpty else { return String(localized: "Unknown line") }
        guard hasMetadata else { return SourceFormatting.neutralLine(phone) }
        guard let sim = sims.first(where: { $0.deviceID == id && $0.phone == phone }) else {
            let tail = String(phone.suffix(4))
            return String(localized: "Previous line ending in \(tail)")
        }
        return sim.label.isEmpty ? sim.phone : "\(sim.label) · \(sim.phone)"
    }

    func sourceLabel(_ item: Message) -> String {
        "\(sourceName(item.deviceID)) · \(lineName(item.receiver, on: item.deviceID))"
    }

    func sourceFormatting(for items: [Message], query: MessageQuery = MessageQuery()) -> SourceFormatting {
        SourceFormatting(devices: devices, sims: state?.metadata?.sims, allLoaded: items, activeFilter: query)
    }
}

private struct SourceDirectoryContent<Content: View>: View {
    @Environment(ReaderStore.self) private var store
    @State private var showLoading = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let directoryState = SourceDirectoryState.resolve(
            hasMetadata: store.hasMetadata,
            deviceCount: store.sourceDevices.count,
            online: store.online,
            syncing: store.syncing,
            failure: store.failure,
            delayElapsed: showLoading
        )
        switch directoryState {
        case let .loading(showIndicator):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Loading sources…")
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: 44)
            .opacity(showIndicator ? 1 : 0)
            .accessibilityHidden(!showIndicator)
            .task {
                if !store.hasMetadata && store.online && !store.syncing {
                    store.invalidate()
                }
                showLoading = false
                try? await Task.sleep(for: .milliseconds(ReaderLoadTiming.indicatorDelayMilliseconds))
                if !Task.isCancelled { showLoading = true }
            }
            .onDisappear { showLoading = false }
        case let .failure(message):
            VStack(alignment: .leading, spacing: 8) {
                DesignStatusBanner(message: message, tone: .error)
                Button("Try again") {
                    Task { await store.refresh() }
                }
            }
            .padding(.vertical, 4)
        case .empty, .loaded:
            content()
        }
    }
}

struct SourceList: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene

    var body: some View {
        @Bindable var scene = scene
        List(selection: $scene.selectedSource) {
            if let viewer = store.me?.device {
                Section("Reading on") {
                    Label(viewer.name, systemImage: "person.crop.circle")
                    Text("Messages are collected on the original Android phones.")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                }
            }

            Section("Android phones") {
                SourceDirectoryContent {
                    if store.sourceDevices.isEmpty {
                        ContentUnavailableView(
                            "No source phones", systemImage: "antenna.radiowaves.left.and.right.slash",
                            description: Text("Connect an Android phone to this Hub to collect messages.")
                        )
                    }
                    ForEach(store.sourceDevices) { device in
                        Button {
                            scene.selectedSource = device.id
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(verbatim: device.name).font(.headline)
                                    let count = store.lines(on: device.id).count
                                    Text("Registered lines · \(count)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                            } icon: {
                                Image(systemName: "rectangle.portrait")
                            }
                        }
                        .buttonStyle(.plain)
                        .tag(device.id)
                        .accessibilityAddTraits(scene.selectedSource == device.id ? .isSelected : [])
                        .accessibilityIdentifier("source.open")
                    }
                }
            }
        }
        .navigationTitle("Sources")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                SettingsButton(registerShortcut: true)
                    .tint(.primary)
            }
        }
        .refreshable { await store.refresh() }
    }
}

struct SourceDetail: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    let deviceID: String

    var body: some View {
        List {
            Section {
                Button("All messages from this phone", systemImage: "bubble.left.and.bubble.right") {
                    scene.showSource(deviceID)
                }
                .accessibilityIdentifier("source.all")
            } footer: {
                Text("The line shown on a message is the line recorded when the phone collected it.")
            }
            Section("Registered lines") {
                SourceDirectoryContent {
                    let lines = store.lines(on: deviceID)
                    if lines.isEmpty {
                        Text("No lines are currently registered.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(lines, id: \.phone) { line in
                        Button {
                            scene.showSource(deviceID, line: line.phone)
                        } label: {
                            Label {
                                Text(verbatim: store.lineName(line.phone, on: deviceID))
                                    .frame(minHeight: 44, alignment: .leading)
                            } icon: {
                                Image(systemName: "simcard")
                            }
                        }
                        .accessibilityHint("Show messages on this line")
                        .accessibilityIdentifier("source.line")
                    }
                }
            }
        }
        .navigationTitle(store.sourceName(deviceID))
        .refreshable { await store.refresh() }
    }
}
