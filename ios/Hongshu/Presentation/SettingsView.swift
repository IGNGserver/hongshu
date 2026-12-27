import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.dismiss) private var dismiss
    private enum ActiveAction: Equatable {
        case sync, clearCache, appLock, logout
    }

    @State private var signingOut = false
    @State private var clearing = false
    @State private var activeAction: ActiveAction?
    @State private var actionTask: Task<Void, Never>?
    @State private var failure: String?

    var presentedAsSheet = false

    var body: some View {
        @Bindable var store = store
        Group {
            Form {
                connection
                Section {
                    NavigationLink {
                        NotificationSettings()
                    } label: {
                        Label("Reminders", systemImage: "bell")
                    }
                    .accessibilityIdentifier("settings.reminders")
                }
                Section("Display and feedback") {
                    Picker("Appearance", selection: $store.appearance) {
                        Text("System").tag(ReaderAppearance.system)
                        Text("Light").tag(ReaderAppearance.light)
                        Text("Dark").tag(ReaderAppearance.dark)
                    }
                    DesignExperienceControls()
                }
                privacy
                Section("Local storage") {
                    LabeledContent("Cached messages", value: store.cacheCount.formatted())
                    Button(role: .destructive) { clearing = true } label: {
                        HStack {
                            Text("Clear cache")
                            if activeAction == .clearCache {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(activeAction != nil)
                    .confirmationDialog("Clear cached messages?", isPresented: $clearing, titleVisibility: .visible) {
                        Button("Clear cache", role: .destructive) { run(.clearCache) { try await store.clearCache() } }
                    } message: {
                        Text("This removes saved messages from this installation. Your Hub history remains available.")
                    }
                }
                Section("Updates") {
                    UpdateCard()
                }
                Section("About") {
                    LabeledContent("App version", value: Bundle.main.object(forInfoDictionaryKey: "HongshuVersion") as? String ?? "–")
                    LabeledContent("Hub version", value: store.me?.version ?? "–")
                    NavigationLink("Diagnostics") {
                        Form {
                            Section("Connection") {
                                LabeledContent("Address", value: store.origin)
                                if let me = store.me {
                                    LabeledContent("This device", value: me.device.name)
                                }
                            }
                            Section("Installation") {
                                Text("Renew personal-certificate signing before expiry and keep the same signing team and app identifier when updating.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .navigationTitle("Diagnostics")
                    }
                }
                Section {
                    Button(role: .destructive) { signingOut = true } label: {
                        HStack {
                            Text("Sign out")
                            if activeAction == .logout {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(activeAction != nil)
                    .accessibilityIdentifier("settings.logout")
                    .confirmationDialog("Sign out of this Hub?", isPresented: $signingOut, titleVisibility: .visible) {
                        Button("Sign out", role: .destructive) { signOut() }
                            .accessibilityIdentifier("settings.confirmLogout")
                    } message: {
                        Text("This clears local messages and unsent read updates in every window. It leaves your Hub history intact.")
                    }
                } footer: {
                    Text("Signing out clears this installation. If you also use the Home Screen web app, sign out there separately.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if presentedAsSheet {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .tint(.primary)
                            .keyboardShortcut(.cancelAction)
                    }
                }
            }
            .onDisappear {
                actionTask?.cancel()
                actionTask = nil
            }
            .alert(
                "Settings could not be updated",
                isPresented: Binding(
                    get: { failure != nil }, set: { if !$0 { failure = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: failure ?? "")
            }
        }
    }

    private var connection: some View {
        Section("Connection") {
            if !store.online {
                Label("Offline", systemImage: "wifi.slash")
            } else if store.connected {
                Label("Live updates connected", systemImage: "bolt.horizontal.circle")
            } else {
                Label("Reconnecting", systemImage: "arrow.clockwise")
            }
            if let me = store.me {
                LabeledContent("Hub", value: me.title)
                if me.cursor > 0, store.syncCursor < me.cursor {
                    ProgressView(
                        "Catching up",
                        value: Double(max(0, store.syncCursor)),
                        total: Double(me.cursor)
                    )
                }
            }
            LabeledContent("Last sync") {
                if let date = store.lastSync {
                    Text(date, format: .dateTime.month().day().hour().minute())
                } else {
                    Text("Not yet synced")
                }
            }
            if store.pendingReads > 0 {
                Label("Pending read updates · \(store.pendingReads)", systemImage: "clock")
            }
            if let message = store.failure {
                DesignStatusBanner(message: message, tone: .error)
            }
            Button {
                run(.sync) { await store.refresh() }
            } label: {
                HStack {
                    Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                    if activeAction == .sync || store.syncing {
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(store.syncing || activeAction != nil)
        }
    }

    private var privacy: some View {
        @Bindable var store = store
        return Section {
            Toggle("Hide message previews", isOn: $store.hidePreviews)
            HStack {
                Toggle(
                    "Require device authentication",
                    isOn: Binding(
                        get: { store.appLock },
                        set: { value in run(.appLock) { try await store.setAppLock(value) } }
                    ))
                .disabled(activeAction != nil)
                if activeAction == .appLock {
                    ProgressView().controlSize(.small)
                }
            }
            if store.appLock {
                Button("Lock now", systemImage: "lock") { store.lock() }
            }
            if let contact = scene.inbox.localNumber {
                LabeledContent("Local contact", value: contact.name.isEmpty ? contact.phone : contact.name)
                Button("Forget selected contact") { scene.inbox.clearContact() }
            }
        } header: {
            Text("Privacy")
        } footer: {
            Text("When unlocked, the app switcher shows the current screen, so visible messages, contacts, searches, and lines may appear in multitasking previews. Previews and collapsed cards hide recognized codes, and leaving the active app collapses revealed codes and passwords.")
        }
    }

    private func run(_ action: ActiveAction, _ operation: @escaping @MainActor () async throws -> Void) {
        guard activeAction == nil else { return }
        activeAction = action
        actionTask = Task {
            defer {
                if activeAction == action { activeAction = nil }
                actionTask = nil
            }
            do {
                try await operation()
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private func signOut() {
        guard activeAction == nil else { return }
        activeAction = .logout
        // Detached from actionTask so dismissing Settings does not cancel logout teardown.
        Task {
            defer { if activeAction == .logout { activeAction = nil } }
            await store.logout()
        }
    }
}

private struct NotificationSettings: View {
    private enum ActiveAction: Equatable {
        case mode(ReminderMode)
        case testAlert
    }

    @Environment(ReaderStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var activeAction: ActiveAction?
    @State private var actionTask: Task<Void, Never>?
    @State private var failure: String?
    @State private var testScheduled = false

    var body: some View {
        Form {
            Section {
                option(.inApp, title: "In-app only", detail: "Read live updates while the app is open.")
                option(
                    .local, title: "Occasional background checks",
                    detail: "The system decides when to run. Checks may be hours apart or never run. Locked data can prevent them.")
                if store.canOfferWebPush {
                    option(
                        .web, title: "Home Screen web app",
                        detail: "Use a separate web sign-in for generic alerts. Tapping an alert opens the web app.")
                } else {
                    Text("Home Screen alerts require a reachable Hub with generic Web Push enabled.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("For urgent codes, open Hongshu and sync. This installation has no native remote push service.")
            }
            if let message = failure {
                DesignStatusBanner(message: message, tone: .error)
            }
            if store.reminderMode == .local || store.notificationDenied {
                local
            }
            if store.reminderMode == .web && store.canOfferWebPush {
                web
            }
        }
        .navigationTitle("Reminders")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            actionTask?.cancel()
            actionTask = nil
        }
    }

    private func option(_ mode: ReminderMode, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        Button {
            run(.mode(mode)) { try await store.setReminderMode(mode) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                if activeAction == .mode(mode) {
                    ProgressView().controlSize(.small)
                } else if store.reminderMode == mode {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(activeAction != nil)
        .accessibilityAddTraits(store.reminderMode == mode ? .isSelected : [])
    }

    private var local: some View {
        Section {
            Text(verbatim: store.notificationStatus)
            Text(verbatim: store.refreshStatus)
            if let request = store.refreshRequested {
                LabeledContent("Last request", value: request.formatted())
            }
            if let runDate = store.refreshExecuted {
                LabeledContent("Last background check", value: runDate.formatted())
            } else {
                Text("The system hasn’t run a check yet.")
            }
            if store.notificationDenied, let settings = URL(string: UIApplication.openSettingsURLString) {
                Button("Open System Settings") { openURL(settings) }
            } else if store.reminderMode == .local {
                Button {
                    run(.testAlert) {
                        try await store.testNotification()
                        testScheduled = true
                    }
                } label: {
                    HStack {
                        Text("Schedule a test alert")
                        if activeAction == .testAlert {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(activeAction != nil)
                if testScheduled { Text("Test scheduled. Leave the app to see the alert.") }
            }
        } header: {
            Text("Local reminders")
        } footer: {
            Text("A scheduled test only checks notification presentation. It cannot verify background refresh.")
        }
    }

    private var web: some View {
        Section {
            Text("In Safari, add your trusted Hub to the Home Screen as a web app.")
            Text("Launch its icon and sign in separately. That web session is an administrator and has its own privacy settings.")
            Text("Enable notifications there. Check a test SMS on the lock screen. Only a generic alert should appear.")
            Text("Old alerts can show previews. Verify that all workers are updated and older deliveries have expired.")
            if let date = store.webConfirmed {
                LabeledContent("Last verified by you", value: date.formatted())
            }
            Button("I verified a generic alert") { store.webConfirmed = Date() }
        } header: {
            Text("Set up web alerts")
        } footer: {
            Text("The web subscription is independent. To stop alerts, unsubscribe and sign out in the web app.")
        }
    }

    private func run(_ action: ActiveAction, _ operation: @escaping @MainActor () async throws -> Void) {
        guard activeAction == nil else { return }
        failure = nil
        activeAction = action
        actionTask = Task {
            defer {
                if activeAction == action { activeAction = nil }
                actionTask = nil
            }
            do {
                try await operation()
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
