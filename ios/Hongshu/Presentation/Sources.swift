import SwiftUI

extension ReaderStore {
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
                if store.sourceDevices.isEmpty {
                    ContentUnavailableView(
                        "No source phones", systemImage: "antenna.radiowaves.left.and.right.slash",
                        description: Text("Connect an Android phone to this Hub to collect messages.")
                    )
                }
            }
        }
        .navigationTitle("Sources")
        .toolbar { ToolbarItem(placement: .primaryAction) { SettingsButton() } }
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
        .navigationTitle(store.sourceName(deviceID))
        .refreshable { await store.refresh() }
    }
}
