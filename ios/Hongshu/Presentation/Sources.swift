import SwiftUI

enum SourceFormatting {
    private static let maxPrefixGraphemes = 20

    private static func uniqueLines(in sims: [SIM]) -> [SIM] {
        var seen = Set<String>()
        return sims.filter { !$0.phone.isEmpty && seen.insert("\($0.deviceID)|\($0.phone)").inserted }
    }

    private static func activePhones(in devices: [Device]) -> [Device] {
        devices.filter { $0.kind == "android" && !$0.revoked }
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

    static func shortLine(
        deviceID: String,
        receiver: String,
        devices: [Device],
        sims: [SIM],
        activeFilter: MessageQuery = MessageQuery()
    ) -> String {
        let lines = uniqueLines(in: sims).filter {
            (activeFilter.device.isEmpty || $0.deviceID == activeFilter.device)
                && (activeFilter.sim.isEmpty || $0.phone == activeFilter.sim)
        }
        let phones = activePhones(in: devices)
        let devName = deviceName(deviceID, in: devices)

        guard !receiver.isEmpty else {
            let unknown = String(localized: "Unknown line")
            if activeFilter.device.isEmpty, phones.count > 1 {
                return joined(devName, unknown)
            }
            return clamp(unknown)
        }

        guard let index = lines.firstIndex(where: { $0.deviceID == deviceID && $0.phone == receiver }) else {
            let past: String
            if let tail = tailDigits(receiver) {
                past = String(localized: "Past line \(tail)")
            } else {
                past = String(localized: "Past line")
            }
            return clamp(past)
        }

        // Compare the actual display strings after each shortening step.
        // A raw label can also collide with another line's generated label.
        func label(_ line: SIM) -> String {
            let name = line.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? (tailDigits(line.phone) ?? line.phone) : name
        }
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
            guard let tail = tailDigits(line.phone), label(line) != tail else { continue }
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
        return names[index]
    }

    static func rowPrefix(
        for item: Message,
        devices: [Device],
        sims: [SIM],
        activeFilter: MessageQuery = MessageQuery()
    ) -> String? {
        if !activeFilter.device.isEmpty, !activeFilter.sim.isEmpty {
            return nil
        }
        let lines = uniqueLines(in: sims)
        let phones = activePhones(in: devices)
        let knownCurrent = !item.receiver.isEmpty
            && lines.contains { $0.deviceID == item.deviceID && $0.phone == item.receiver }
        if phones.count <= 1, lines.count <= 1, knownCurrent {
            return nil
        }
        return shortLine(
            deviceID: item.deviceID,
            receiver: item.receiver,
            devices: devices,
            sims: sims,
            activeFilter: activeFilter
        )
    }

    static func threadHeader(
        for item: Message,
        previous: Message?,
        allLoaded: [Message],
        moreEarlier: Bool,
        query: MessageQuery,
        isolatedFocus: Bool,
        devices: [Device],
        sims: [SIM]
    ) -> String? {
        let pinnedLine = !query.device.isEmpty && !query.sim.isEmpty
        if let previous {
            guard !MessageGrouping.sameSource(previous, item) else { return nil }
            return shortLine(
                deviceID: item.deviceID,
                receiver: item.receiver,
                devices: devices,
                sims: sims,
                activeFilter: query
            )
        }
        if pinnedLine { return nil }
        let lines = uniqueLines(in: sims)
        let phones = activePhones(in: devices)
        let singleThreadSource = allLoaded.allSatisfy { MessageGrouping.sameSource(item, $0) }
        let knownCurrent = !item.receiver.isEmpty
            && lines.contains { $0.deviceID == item.deviceID && $0.phone == item.receiver }
        let provenUnique = !isolatedFocus && !moreEarlier && singleThreadSource
            && knownCurrent && phones.count <= 1 && lines.count <= 1
        guard !provenUnique else { return nil }
        return shortLine(
            deviceID: item.deviceID,
            receiver: item.receiver,
            devices: devices,
            sims: sims,
            activeFilter: query
        )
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
        guard let sim = sims.first(where: { $0.deviceID == id && $0.phone == phone }) else {
            let tail = String(phone.suffix(4))
            return String(localized: "Previous line ending in \(tail)")
        }
        return sim.label.isEmpty ? sim.phone : "\(sim.label) · \(sim.phone)"
    }

    func sourceLabel(_ item: Message) -> String {
        "\(sourceName(item.deviceID)) · \(lineName(item.receiver, on: item.deviceID))"
    }

    func shortRowSource(for item: Message, activeFilter: MessageQuery = MessageQuery()) -> String? {
        SourceFormatting.rowPrefix(for: item, devices: devices, sims: sims, activeFilter: activeFilter)
    }

    func shortThreadSource(
        for item: Message,
        previous: Message?,
        allLoaded: [Message],
        moreEarlier: Bool,
        query: MessageQuery,
        isolatedFocus: Bool
    ) -> String? {
        SourceFormatting.threadHeader(
            for: item,
            previous: previous,
            allLoaded: allLoaded,
            moreEarlier: moreEarlier,
            query: query,
            isolatedFocus: isolatedFocus,
            devices: devices,
            sims: sims
        )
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
