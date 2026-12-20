import SwiftUI

struct ConnectionView: View {
    private enum Field { case origin, name, password }
    @Environment(ReaderStore.self) private var store
    @FocusState private var focus: Field?
    @State private var origin = ""
    @State private var name = ""
    @State private var password = ""
    @State private var running = false
    @State private var tested = false
    @State private var failure: String?

    private var normalized: String? { try? HubOrigin(origin).value }

    var body: some View {
        NavigationStack {
            Form {
                #if DEBUG && targetEnvironment(simulator)
                if let port = ProcessInfo.processInfo.environment["HONGSHU_UI_PORT"].flatMap(UInt16.init),
                    let secret = ProcessInfo.processInfo.environment["HONGSHU_UI_PASSWORD"]
                {
                    Button("Connect to simulator fixture") {
                        origin = "http://127.0.0.1:\(port)"
                        password = secret
                        name = "UI Test"
                        perform()
                    }
                    .accessibilityIdentifier("fixture.connect")
                }
                #endif
                Section {
                    Label("Read messages from your Hub", systemImage: "bubble.left.and.bubble.right")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("Messages are collected only on the source phone. This device can read them and update shared read status.")
                        .foregroundStyle(.secondary)
                }
                Section {
                    TextField("https://hub.example.com", text: $origin)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .origin)
                        .submitLabel(.next)
                        .onSubmit { focus = .name }
                        .accessibilityLabel("Hub address")
                        .accessibilityIdentifier("login.origin")
                        .onChange(of: origin) {
                            tested = false
                            failure = nil
                        }
                    Button("Test connection", systemImage: "network") { perform(testOnly: true) }
                        .disabled(origin.isEmpty)
                        .accessibilityIdentifier("login.test")
                } header: {
                    Text("Hub address")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let normalized {
                            Label(normalized, systemImage: tested ? "checkmark.circle" : "lock")
                            if tested { Text("The Hub is reachable.") }
                        } else {
                            Text("Use a trusted HTTPS address without a path. Nearby Hubs may need local network access.")
                        }
                    }
                }
                Section {
                    TextField("Device name (optional)", text: $name)
                        .focused($focus, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                        .accessibilityIdentifier("login.name")
                    SecureField("Hub password", text: $password)
                        .textContentType(.password)
                        .focused($focus, equals: .password)
                        .submitLabel(.go)
                        .onSubmit { perform() }
                        .accessibilityIdentifier("login.password")
                } footer: {
                    Text("Your password is sent only to this Hub. The app keeps a device session in Keychain.")
                }
                Section {
                    if running {
                        ProgressView("Connecting…")
                    } else {
                        Button("Sign in") { perform() }
                            .disabled(origin.isEmpty || password.isEmpty)
                            .accessibilityIdentifier("login.submit")
                    }
                    if let message = failure ?? store.failure {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.primary)
                            .accessibilityIdentifier("login.status")
                    }
                }
            }
            .disabled(running)
            .navigationTitle("Hongshu")
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func perform(testOnly: Bool = false) {
        guard !running, !origin.isEmpty, testOnly || !password.isEmpty else { return }
        focus = nil
        failure = nil
        running = true
        Task {
            defer { running = false }
            do {
                if testOnly {
                    try await store.testConnection(origin: origin)
                    tested = true
                } else {
                    let secret = password
                    password = ""
                    try await store.login(origin: origin, name: name, password: secret)
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
