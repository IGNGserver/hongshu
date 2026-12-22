import SwiftUI
import UIKit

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

    @State private var testSuccess = 0
    @State private var requestFailure = 0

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
                    ConnectBrandHeader(
                        title: "Hongshu",
                        subtitle: "Read messages and verification codes from your Hub.",
                        symbol: "bubble.left.and.bubble.right"
                    )
                }
                .listRowBackground(Color.clear)

                Section {
                    TextField("https://hub.example.com", text: $origin)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .designTextFieldStyle()
                        .focused($focus, equals: .origin)
                        .submitLabel(.next)
                        .onSubmit { focus = .name }
                        .accessibilityLabel("Hub address")
                        .accessibilityIdentifier("login.origin")
                        .onChange(of: origin) {
                            tested = false
                            failure = nil
                        }
                    if let normalized {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: normalized)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                if tested {
                                    Text("The Hub is reachable.")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: tested ? "checkmark.circle.fill" : "lock.shield.fill")
                                .foregroundStyle(tested ? Color.green : Color.secondary)
                        }
                    }
                } header: {
                    Text("Hub address")
                } footer: {
                    Text("Use a trusted HTTPS address without a path. Nearby Hubs may need local network access.")
                }

                Section {
                    TextField("Device name (optional)", text: $name)
                        .designTextFieldStyle()
                        .focused($focus, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                        .accessibilityIdentifier("login.name")
                    SecretField(
                        title: "Hub password",
                        text: $password,
                        submitLabel: .go,
                        accessibilityIdentifier: "login.password",
                        onSubmit: { perform() }
                    )
                    .designTextFieldStyle()
                    .focused($focus, equals: .password)
                    .accessibilityLabel("Hub password")
                } footer: {
                    Text("Your password is sent only to this Hub. Your device session is stored securely on this device.")
                }

                if let message = failure ?? store.failure {
                    Section {
                        DesignStatusBanner(message: message, tone: .error)
                            .accessibilityIdentifier("login.status")
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            Link("Open System Settings", destination: url)
                        }
                    }
                }

                Section {
                    VStack(spacing: 10) {
                        Button {
                            perform()
                        } label: {
                            HStack(spacing: 8) {
                                if running { ProgressView() }
                                Text(running ? "Connecting…" : "Sign in")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .controlSize(.large)
                        .designPrimaryAction()
                        .disabled(running || origin.isEmpty || password.isEmpty)
                        .accessibilityIdentifier("login.submit")

                        DesignGlassGroup {
                            Button {
                                perform(testOnly: true)
                            } label: {
                                Label("Test connection", systemImage: "network")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.regular)
                            .designSecondaryAction()
                            .disabled(running || origin.isEmpty)
                            .accessibilityIdentifier("login.test")
                        }
                    }
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
            }
            .designFormContainer()
            .disabled(running)
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .designHaptic(.success, trigger: testSuccess)
            .designHaptic(.error, trigger: requestFailure)
        }
    }

    private func perform(testOnly: Bool = false) {
        guard !running, !origin.isEmpty, testOnly || !password.isEmpty else { return }
        focus = nil
        failure = nil
        running = true
        let secret = password
        Task {
            defer { running = false }
            do {
                if testOnly {
                    try await store.testConnection(origin: origin)
                    tested = true
                    testSuccess += 1
                } else {
                    try await store.login(origin: origin, name: name, password: secret)
                    password = ""
                }
            } catch {
                failure = error.localizedDescription
                requestFailure += 1
            }
        }
    }
}
