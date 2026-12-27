import ContactsUI
import SwiftUI

enum MessageGroup: String {
    case all = ""
    case otp, other, personal, notification, promotion, spam, pending

    static func allowed(ai: Bool) -> [Self] {
        ai ? [.all, .otp, .personal, .notification, .promotion, .spam, .pending] : [.all, .otp, .other]
    }

    var countKey: String { self == .all ? "all" : rawValue }

    var categoryTitle: String {
        self == .otp ? String(localized: "Code messages") : title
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

    var menuTitle: String {
        switch self {
        case .all: String(localized: "All")
        case .otp: String(localized: "Codes")
        case .other: String(localized: "Other")
        case .personal: String(localized: "Personal")
        case .notification: String(localized: "Notifications")
        case .promotion: String(localized: "Promotions")
        case .spam: String(localized: "Spam")
        case .pending: String(localized: "Pending")
        }
    }

    var menuSymbol: String {
        switch self {
        case .all: "tray"
        case .otp: "number.square"
        case .other: "text.bubble"
        case .personal: "person.2"
        case .notification: "bell"
        case .promotion: "megaphone"
        case .spam: "exclamationmark.octagon"
        case .pending: "clock"
        }
    }
}

struct CountRequest: Equatable {
    let identity: UUID
    let revision: Int
    let query: MessageQuery
}

extension BrowserState {
    func countRequest(identity: UUID, revision: Int, online: Bool) -> CountRequest? {
        guard online, !isCodes, scope.local == nil else { return nil }
        var query = scope.query
        query.group = ""
        return CountRequest(identity: identity, revision: revision, query: query)
    }

    func menuBadgeCount(
        for group: MessageGroup,
        identity: UUID,
        revision: Int,
        online: Bool,
        activeDestination: Bool = true
    ) -> Int64? {
        guard activeDestination,
              let expected = countRequest(identity: identity, revision: revision, online: online),
              expected == totalsKey,
              let count = totals[group.countKey], count >= 0
        else {
            return nil
        }
        return count
    }

    static func formatMenuCount(_ count: Int64) -> String {
        if count >= 100_000 {
            return count.formatted(.number.notation(.compactName))
        }
        return count.formatted()
    }

    static func menuAccessibilityLabel(_ title: String, count: Int64, bundle: Bundle = .main) -> String {
        String(localized: "\(title), messages: \(count.formatted())", bundle: bundle)
    }

    func loadTotals(
        for request: CountRequest?,
        from store: ReaderStore,
        isStillActive: () -> Bool
    ) async {
        guard let request else {
            totalsKey = nil
            totals = [:]
            return
        }
        guard totalsKey != request else { return }
        totalsKey = nil
        totals = [:]
        do {
            try await Task.sleep(for: .milliseconds(300))
            let result = try await store.counts(request.query)
            guard !Task.isCancelled,
                  countRequest(
                      identity: store.identity,
                      revision: store.revision,
                      online: store.online && isStillActive()
                  ) == request
            else { return }
            totals = result
            totalsKey = request
        } catch {
            // Totals are optional. The result list owns connection feedback.
        }
    }
}

struct MessageFilterMenu: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityEnabled) private var accessibilityEnabled
    @Environment(\.designAccent) private var designAccent
    @Bindable var browser: BrowserState
    let compact: Bool

    private var editing: Binding<Bool> {
        Binding(get: { browser.senderDraft != nil }, set: { if !$0 { browser.senderDraft = nil } })
    }

    private var isCompactRoot: Bool {
        compact && !browser.isCodes
    }

    private var selectedGroup: Binding<MessageGroup> {
        Binding(
            get: { MessageGroup(rawValue: browser.scope.query.group) ?? .all },
            set: { browser.chooseGroup($0) }
        )
    }

    var body: some View {
        if compact {
            menu.sheet(isPresented: editing) {
                SenderFilterEditor(browser: browser)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        } else {
            menu.popover(isPresented: editing) {
                SenderFilterEditor(browser: browser)
                    .frame(minWidth: 340, minHeight: 320)
            }
        }
    }

    private var categoryPicker: some View {
        Picker("Category", selection: selectedGroup) {
            ForEach(MessageGroup.allowed(ai: store.me?.aiEnabled == true), id: \.self) { group in
                let count = browser.menuBadgeCount(
                    for: group,
                    identity: store.identity,
                    revision: store.revision,
                    online: store.online && phase == .active,
                    activeDestination: scene.destination == browser.destination
                )
                categoryOption(for: group, count: count)
                    .tag(group)
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    @ViewBuilder
    private func categoryOption(for group: MessageGroup, count: Int64?) -> some View {
        let title = group.menuTitle
        let identifier = "filters.category.\(group.countKey)"
        if let count {
            let exact = BrowserState.menuAccessibilityLabel(title, count: count)
            if #available(iOS 27, *), accessibilityEnabled {
                // The system menu can discard both accessibility attachments
                // on an inline Picker. Its native title always reaches the user.
                Label(exact, systemImage: group.menuSymbol)
                    .accessibilityIdentifier(identifier)
            } else {
                Label(title, systemImage: group.menuSymbol)
                    .badge(Text(verbatim: BrowserState.formatMenuCount(count)))
                    .accessibilityLabel(Text(verbatim: exact))
                    .accessibilityIdentifier(identifier)
            }
        } else {
            Label(title, systemImage: group.menuSymbol)
                .accessibilityIdentifier(identifier)
        }
    }

    private var menu: some View {
        Menu {
            if !browser.isCodes {
                if store.me?.aiEnabled == true {
                    Menu("Category", systemImage: "square.grid.2x2") {
                        categoryPicker
                    }
                    .accessibilityIdentifier("filters.categories")
                } else {
                    Section {
                        categoryPicker
                    }
                }
            }
            Section {
                Menu("Lines", systemImage: "simcard") {
                    let allLinesSelected = browser.scope.query.device.isEmpty && browser.scope.query.sim.isEmpty
                    Button {
                        browser.chooseSource("")
                    } label: {
                        Label("All lines", systemImage: allLinesSelected ? "checkmark" : "simcard.2")
                    }
                    .accessibilityAddTraits(allLinesSelected ? .isSelected : [])
                    ForEach(store.sourceDevices) { device in
                        Menu(device.name) {
                            SourceChoices(browser: browser, device: device)
                        }
                    }
                }
                .accessibilityIdentifier("filters.lines")

                Button("Sender…", systemImage: "person") {
                    browser.senderDraft = browser.scope.query.sender
                }
                .accessibilityIdentifier("filters.editSender")

                if browser.hasFilters {
                    Button("Clear filters", systemImage: "xmark.circle") {
                        browser.clearFilters()
                    }
                    .accessibilityIdentifier("filters.clear")
                }
            }
        } label: {
            triggerLabel
        }
        .tint(browser.hasFilters ? designAccent.resolvedColor : .primary)
        .accessibilityLabel("Filter messages")
        .accessibilityValue(browser.hasFilters ? Text("Filters active") : Text(""))
        .accessibilityIdentifier("filters.open")
    }

    @ViewBuilder
    private var triggerLabel: some View {
        if isCompactRoot {
            if browser.hasFilters {
                Label("Filter", systemImage: "line.3.horizontal.decrease")
                    .labelStyle(.titleAndIcon)
            } else {
                Text("Filter")
            }
        } else {
            Label("Filter messages", systemImage: "line.3.horizontal.decrease")
        }
    }
}

struct SourceChoices: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    let browser: BrowserState
    let device: Device

    var body: some View {
        choice("", title: String(localized: "All messages from this phone"))
        ForEach(store.lines(on: device.id), id: \.phone) { line in
            choice(line.phone, title: store.lineName(line.phone, on: device.id))
        }
    }

    private func choice(_ phone: String, title: String) -> some View {
        let query = browser.scope.query
        let selected = scene.destination == browser.destination && query.device == device.id && query.sim == phone
        return Button {
            scene.destination = browser.destination
            browser.chooseSource(device.id, line: phone)
        } label: {
            Label(title, systemImage: selected ? "checkmark" : (phone.isEmpty ? "rectangle.portrait" : "simcard"))
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(phone.isEmpty ? "filters.device" : "filters.line")
    }
}

struct SidebarCategories: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene

    var body: some View {
        ForEach(MessageGroup.allowed(ai: store.me?.aiEnabled == true), id: \.self) { group in
            let selected = scene.destination == .conversations && scene.inbox.scope.query.group == group.rawValue
            Button(group.categoryTitle, systemImage: selected ? "checkmark" : group.menuSymbol) {
                scene.destination = .conversations
                scene.inbox.chooseGroup(group)
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("sidebar.category.\(group.countKey)")
        }
    }
}

private struct SenderFilterEditor: View {
    @Bindable var browser: BrowserState
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Exact sender or service ID", text: Binding(
                        get: { browser.senderDraft ?? "" },
                        set: { if browser.senderDraft != nil { browser.senderDraft = $0 } }
                    ))
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("filters.sender")
                    .onSubmit { browser.applySender() }
                } footer: {
                    Text("Search terms are sent to your Hub.")
                }
            }
            .navigationTitle("Exact sender or service ID")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { focused = true }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { browser.senderDraft = nil }
                        .tint(.primary)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("filters.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { browser.applySender() }
                        .tint(.primary)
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
                Label(group.title, systemImage: group.menuSymbol)
            }
            if !query.q.isEmpty {
                Label(query.q, systemImage: "magnifyingglass")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}
