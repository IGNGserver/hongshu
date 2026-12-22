import ContactsUI
import SwiftUI

enum MessageGroup: String {
    case all = ""
    case otp, other, personal, notification, promotion, spam, pending

    static func allowed(ai: Bool) -> [Self] {
        ai ? [.all, .otp, .personal, .notification, .promotion, .spam, .pending] : [.all, .otp, .other]
    }

    var title: String {
        switch self {
        case .all: String(localized: "All categories")
        case .otp: String(localized: "Codes")
        case .other: String(localized: "Other")
        case .personal: String(localized: "Personal")
        case .notification: String(localized: "Notifications")
        case .promotion: String(localized: "Promotions")
        case .spam: String(localized: "Spam")
        case .pending: String(localized: "Pending")
        }
    }
}

struct SearchFilters: View {
    @Environment(ReaderStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Bindable var browser: BrowserState
    @State private var counts: [String: Int64] = [:]

    init(browser: BrowserState) { self.browser = browser }

    private var phones: [String] {
        let id = browser.filterDraft.device
        let visible = store.sims.filter { id.isEmpty || $0.deviceID == id }
        return Set(visible.map(\.phone)).sorted()
    }

    private var countQuery: MessageQuery {
        var query = browser.filterDraft
        query.group = ""
        return query
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Source", selection: $browser.filterDraft.device) {
                        Text("All phones").tag("")
                        ForEach(store.sourceDevices) { device in
                            Text(verbatim: device.name).tag(device.id)
                        }
                    }
                    .onChange(of: browser.filterDraft.device) {
                        if !phones.contains(browser.filterDraft.sim) { browser.filterDraft.sim = "" }
                    }
                    Picker("Line", selection: $browser.filterDraft.sim) {
                        Text("All lines").tag("")
                        ForEach(phones, id: \.self) { phone in
                            let source = browser.filterDraft.device
                            Text(verbatim: source.isEmpty ? phone : store.lineName(phone, on: source))
                                .tag(phone)
                        }
                    }
                    TextField("Exact sender or service ID", text: $browser.filterDraft.sender)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("filters.sender")
                } footer: {
                    Text("Filters and text searches go to your Hub. Counts refer to messages, including messages on other pages.")
                }
                if !browser.isCodes {
                    Section("Category") {
                        Picker("Category", selection: $browser.filterDraft.group) {
                            ForEach(MessageGroup.allowed(ai: store.me?.aiEnabled == true), id: \.self) { group in
                                let key = group == .all ? "all" : group.rawValue
                                if let count = counts[key] {
                                    Text(verbatim: "\(group.title) · \(count.formatted())").tag(group.rawValue)
                                } else {
                                    Text(verbatim: group.title).tag(group.rawValue)
                                }
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                }
                Button("Clear filters") {
                    browser.filterDraft = MessageQuery(q: browser.filterDraft.q, group: browser.isCodes ? "otp" : "")
                }
            }
            .task(id: countQuery) {
                let request = countQuery
                counts = [:]
                guard store.online, !browser.isCodes else { return }
                do {
                    try await Task.sleep(for: .milliseconds(300))
                    let result = try await store.counts(request)
                    if !Task.isCancelled, countQuery == request { counts = result }
                } catch {
                    // Counts are optional. The main query reports connection errors.
                }
            }
            .navigationTitle("Filter messages")
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("filters.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        browser.scope.query = browser.filterDraft
                        browser.thread = nil
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("filters.apply")
                }
            }
        }
    }
}

struct ContactPicker: UIViewControllerRepresentable {
    let picked: @MainActor (LocalNumber?) -> Void
    let cancelled: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.displayedPropertyKeys = [CNContactPhoneNumbersKey]
        picker.predicateForEnablingContact = NSPredicate(format: "phoneNumbers.@count > 0")
        // Always ask the owner to choose the actual number, even with one match.
        picker.predicateForSelectionOfContact = NSPredicate(value: false)
        picker.predicateForSelectionOfProperty = NSPredicate(format: "key == %@", CNContactPhoneNumbersKey)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: CNContactPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, @preconcurrency CNContactPickerDelegate {
        private let parent: ContactPicker

        init(parent: ContactPicker) { self.parent = parent }

        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { parent.cancelled() }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect property: CNContactProperty) {
            guard let number = property.value as? CNPhoneNumber else {
                parent.picked(nil)
                return
            }
            let contact = property.contact
            let keys = CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
            let name = contact.areKeysAvailable([keys]) ? CNContactFormatter.string(from: contact, style: .fullName) : nil
            parent.picked(LocalNumber(name: name ?? "", number: number.stringValue))
        }
    }
}

struct ScopeLabel: View {
    @Environment(ReaderStore.self) private var store
    let query: MessageQuery
    var includePeer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !query.device.isEmpty {
                Label(store.sourceName(query.device), systemImage: "rectangle.portrait")
            }
            if !query.sim.isEmpty {
                let line = query.device.isEmpty ? query.sim : store.lineName(query.sim, on: query.device)
                Label(line, systemImage: "simcard")
            }
            if includePeer, !query.sender.isEmpty {
                Label(query.sender, systemImage: "person")
            }
            if !query.group.isEmpty, let group = MessageGroup(rawValue: query.group) {
                Label(group.title, systemImage: "tag")
            }
            if !query.q.isEmpty {
                Label(query.q, systemImage: "magnifyingglass")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}
