import SwiftUI
import UIKit

enum ConnectionOperation: Equatable {
    case idle, testing, signingIn
}

struct ConnectionPresentation {
    enum Probe: Equatable {
        case idle, reachable, failed(HubError)
    }

    var origin = "" {
        didSet {
            guard origin != oldValue else { return }
            probe = .idle
            signInError = nil
        }
    }
    private(set) var operation = ConnectionOperation.idle
    private(set) var probe = Probe.idle
    var signInError: HubError?
    var normalized: String? { try? HubOrigin(origin).value }

    func canStart(_ action: ConnectionOperation, hasPassword: Bool) -> Bool {
        guard operation == .idle, normalized != nil else { return false }
        return action == .testing || (action == .signingIn && hasPassword)
    }

    mutating func begin(_ action: ConnectionOperation, hasPassword: Bool) -> Bool {
        guard canStart(action, hasPassword: hasPassword) else { return false }
        operation = action
        if action == .testing { probe = .idle }
        signInError = nil
        return true
    }

    mutating func finish(error: HubError? = nil) {
        switch operation {
        case .idle: return
        case .testing: probe = error.map(Probe.failed) ?? .reachable
        case .signingIn: signInError = error
        }
        operation = .idle
    }

    mutating func cancel() {
        operation = .idle
    }
}

struct ConnectionView: View {
    private enum Field { case origin, name, password }
    @Environment(ReaderStore.self) private var store
    @FocusState private var focus: Field?
    @State private var state = ConnectionPresentation()
    @State private var request: Task<Void, Never>?
    @State private var name = ""
    @State private var password = ""
    @State private var testSuccess = 0
    @State private var requestFailure = 0

    var body: some View {
        NavigationStack {
            Form {
                #if DEBUG && targetEnvironment(simulator)
                if let port = ProcessInfo.processInfo.environment["HONGSHU_UI_PORT"].flatMap(UInt16.init),
                    let secret = ProcessInfo.processInfo.environment["HONGSHU_UI_PASSWORD"]
                {
                    Button("Connect to simulator fixture") {
                        let scenario = ProcessInfo.processInfo.environment["HONGSHU_UI_SCENARIO"]
                        state.origin = "http://127.0.0.1:\(port)"
                        password = secret
                        name = scenario.map { "UI Test:\($0)" } ?? "UI Test"
                        perform(.signingIn)
                    }
                    .accessibilityIdentifier("fixture.connect")
                    .disabled(state.operation != .idle)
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
                    TextField("https://hub.example.com", text: $state.origin)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .origin)
                        .submitLabel(.next)
                        .onSubmit { focus = .name }
                        .accessibilityLabel("Hub address")
                        .accessibilityIdentifier("login.origin")
                        .disabled(state.operation != .idle)
                    if let normalized = state.normalized {
                        Text(verbatim: normalized)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else if !state.origin.isEmpty && focus != .origin {
                        failure(.invalidOrigin)
                    }
                    switch state.probe {
                    case .idle: EmptyView()
                    case .reachable:
                        DesignStatusBanner(message: String(localized: "The Hub is reachable."), tone: .success)
                            .accessibilityIdentifier("login.status")
                    case .failed(let error): failure(error)
                    }
                } header: {
                    Text("Hub address")
                } footer: {
                    Text("Use a trusted HTTPS address without a path. Nearby Hubs may need local network access.")
                }

                Section {
                    Button { perform(.testing) } label: {
                        actionLabel(.testing, height: DesignMetrics.secondaryActionHeight)
                    }
                    .controlSize(.large)
                    .designSecondaryAction()
                    .disabled(!state.canStart(.testing, hasPassword: false))
                    .accessibilityIdentifier("login.test")
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)

                Section {
                    TextField("Device name (optional)", text: $name)
                        .focused($focus, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                        .accessibilityIdentifier("login.name")
                    SecretField(
                        focus: $focus, field: .password,
                        title: "Hub password",
                        text: $password,
                        submitLabel: .go,
                        accessibilityIdentifier: "login.password",
                        onSubmit: { perform(.signingIn) }
                    )
                } header: {
                    Text("This device")
                } footer: {
                    Text("Your password is sent only to this Hub. Your device session is stored securely on this device.")
                }
                .disabled(state.operation != .idle)

                Section {
                    Button { perform(.signingIn) } label: {
                        actionLabel(.signingIn, height: DesignMetrics.primaryActionHeight)
                    }
                    .controlSize(.large)
                    .designPrimaryAction()
                    .disabled(!state.canStart(.signingIn, hasPassword: !password.isEmpty))
                    .accessibilityIdentifier("login.submit")
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)

                if let error = state.signInError {
                    Section { failure(error, id: "login.signInError") }
                } else if let message = store.failure {
                    Section { DesignStatusBanner(message: message) }
                }
            }
            .designFormContainer(maxWidth: DesignMetrics.connectionMaxWidth)
            .onDisappear {
                request?.cancel()
                state = ConnectionPresentation()
                password = ""
            }
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .designHaptic(.success, trigger: testSuccess)
            .designHaptic(.error, trigger: requestFailure)
        }
    }

    @ViewBuilder
    private func failure(_ error: HubError, id: String = "login.status") -> some View {
        DesignStatusBanner(message: error.localizedDescription)
            .accessibilityIdentifier(id)
        if error == .localNetwork, let url = URL(string: UIApplication.openSettingsURLString) {
            Link("Open System Settings", destination: url)
        }
    }

    private func actionLabel(_ action: ConnectionOperation, height: CGFloat) -> some View {
        let busy = state.operation == action
        return ZStack {
            idleActionContent(action)
                .hidden()
                .accessibilityHidden(true)
            busyActionContent(action)
                .hidden()
                .accessibilityHidden(true)
            if busy {
                busyActionContent(action)
            } else {
                idleActionContent(action)
            }
        }
        .font(.body.weight(.semibold))
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, DesignMetrics.spacing16)
        .frame(maxWidth: .infinity, minHeight: height)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func idleActionContent(_ action: ConnectionOperation) -> some View {
        if action == .testing {
            Label("Test connection", systemImage: "network")
        } else {
            Text("Sign in")
        }
    }

    private func busyActionContent(_ action: ConnectionOperation) -> some View {
        HStack(spacing: DesignMetrics.spacing8) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            if action == .testing {
                Text("Testing…")
            } else {
                Text("Signing in…")
            }
        }
    }

    private func perform(_ action: ConnectionOperation) {
        guard state.begin(action, hasPassword: !password.isEmpty) else { return }
        focus = nil
        let identity = store.identity
        let address = state.origin
        request = Task {
            defer {
                if state.operation == action {
                    state.cancel()
                }
            }
            do {
                if action == .testing {
                    try await store.testConnection(origin: address)
                } else {
                    try await store.login(origin: address, name: name, password: password)
                }
                guard !Task.isCancelled else { return }
                guard store.identity == identity else { return }
                state.finish()
                if action == .testing { testSuccess += 1 }
            } catch {
                guard !Task.isCancelled else { return }
                guard store.identity == identity else { return }
                let problem = HubError.transport(error)
                state.finish(error: problem)
                requestFailure += 1
                switch problem {
                case .invalidName: focus = .name
                case .invalidPassword: focus = .password
                case .invalidOrigin: focus = .origin
                default: break
                }
            }
        }
    }
}
