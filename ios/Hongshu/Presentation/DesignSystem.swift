import SwiftUI
import UIKit

enum DesignAccent: String, CaseIterable, Identifiable, Sendable {
    case system, blue, green, purple, teal, orange, rose

    var id: Self { self }

    static func resolve(_ raw: String) -> Color {
        (DesignAccent(rawValue: raw) ?? .system).resolvedColor
    }

    var resolvedColor: Color {
        color ?? HongshuTheme.brand
    }

    /// Returns `nil` for `.system` so root window chrome keeps native iOS
    /// monochrome navigation/toolbar styling rather than forcing blue everywhere.
    var windowTint: Color? {
        color
    }

    var color: Color? {
        switch self {
        case .system: nil
        case .blue: .blue
        case .green: .green
        case .purple: .purple
        case .teal: .teal
        case .orange: .orange
        case .rose: .pink
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .system: "Hongshu default"
        case .blue: "Blue"
        case .green: "Green"
        case .purple: "Purple"
        case .teal: "Teal"
        case .orange: "Orange"
        case .rose: "Rose"
        }
    }
}

enum DesignMotion: String, CaseIterable, Identifiable, Sendable {
    case system, reduced, full

    func disablesAnimations(systemReduced: Bool) -> Bool {
        systemReduced || self == .reduced
    }

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .reduced: "Reduced"
        case .full: "Full"
        }
    }
}

enum DesignHaptics: String, CaseIterable, Identifiable, Sendable {
    case off, standard, enhanced

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .off: "Off"
        case .standard: "Standard"
        case .enhanced: "Enhanced"
        }
    }
}

enum DesignMetrics {
    static let formMaxWidth: CGFloat = 680
    static let readingMaxWidth: CGFloat = 720
    static let wideMaxWidth: CGFloat = 1024
    static let cardRadius: CGFloat = 22
    static let bubbleRadius: CGFloat = 21
    static let bubbleMaxWidth: CGFloat = 520
    static let bubbleTailWidth: CGFloat = 6
    static let bubbleHorizontalPadding: CGFloat = 14
    static let bubbleVerticalPadding: CGFloat = 9
    static let minimumHitSize: CGFloat = 44
    static let primaryActionHeight: CGFloat = 50
    static let secondaryActionHeight: CGFloat = 46
    static let connectionMaxWidth: CGFloat = 540
    static let spacing2: CGFloat = 2
    static let spacing4: CGFloat = 4
    static let spacing6: CGFloat = 6
    static let spacing8: CGFloat = 8
    static let spacing12: CGFloat = 12
    static let spacing16: CGFloat = 16
    static let spacing20: CGFloat = 20
    static let spacing24: CGFloat = 24
    static let insetRadius: CGFloat = 12
}

enum DesignFeedback: Equatable, Sendable {
    case lightImpact
    case success
    case warning
    case error
}

enum DesignBannerTone: Sendable {
    case error
    case warning
    case success

    var color: Color {
        switch self {
        case .error: .red
        case .warning: .orange
        case .success: .green
        }
    }

    var symbol: String {
        switch self {
        case .error: "exclamationmark.triangle.fill"
        case .warning: "exclamationmark.circle.fill"
        case .success: "checkmark.circle.fill"
        }
    }
}

struct ConnectBrandHeader: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let symbol: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.largeTitle.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: 64, height: 64)
                .background(
                    TintShapeStyle().opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .accessibilityHidden(true)
            Text(title)
                .font(.title2.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

struct SecretField<Field: Hashable>: View {
    @Environment(\.scenePhase) private var phase
    let focus: FocusState<Field?>.Binding
    let field: Field
    let title: LocalizedStringKey
    @Binding var text: String
    var submitLabel: SubmitLabel = .go
    var accessibilityIdentifier: String? = nil
    var onSubmit: () -> Void = {}
    @State private var revealed = false

    var body: some View {
        let visiblePlaintext = revealed && phase == .active
        HStack(spacing: 8) {
            Group {
                if visiblePlaintext {
                    TextField(title, text: $text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                } else {
                    SecureField(title, text: $text)
                }
            }
            .focused(focus, equals: field)
            .accessibilityLabel(Text(title))
            .textContentType(.password)
            .submitLabel(submitLabel)
            .onSubmit(onSubmit)
            .modifier(OptionalAccessibilityIdentifier(id: accessibilityIdentifier))

            Button {
                guard phase == .active else { return }
                let editing = focus.wrappedValue == field
                revealed.toggle()
                if editing {
                    Task { @MainActor in
                        if phase == .active { focus.wrappedValue = field }
                    }
                }
            } label: {
                Image(systemName: visiblePlaintext ? "eye.slash" : "eye")
                    .foregroundStyle(.secondary)
                    .frame(minWidth: DesignMetrics.minimumHitSize, minHeight: DesignMetrics.minimumHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(visiblePlaintext ? Text("Hide password") : Text("Show password"))
        }
        .onChange(of: phase) {
            if phase != .active { revealed = false }
        }
    }
}

private struct OptionalAccessibilityIdentifier: ViewModifier {
    let id: String?

    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}

struct DesignStatusBanner: View {
    let message: String
    var tone: DesignBannerTone = .error

    var body: some View {
        Label {
            Text(verbatim: message)
                .font(.callout)
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: tone.symbol)
                .foregroundStyle(tone.color)
        }
        .accessibilityElement(children: .combine)
    }
}

struct DesignExperienceControls: View {
    var accentSelection: Binding<String>? = nil
    @AppStorage("design.accent") private var storedAccent = DesignAccent.system.rawValue
    @AppStorage("design.motion") private var motion = DesignMotion.system.rawValue
    @AppStorage("design.haptics") private var haptics = DesignHaptics.standard.rawValue

    private var activeAccent: Binding<String> {
        accentSelection ?? $storedAccent
    }

    var body: some View {
        Picker("Accent", selection: activeAccent) {
            ForEach(DesignAccent.allCases) { accent in
                Text(accent.title).tag(accent.rawValue)
            }
        }
        Picker("Motion", selection: $motion) {
            ForEach(DesignMotion.allCases) { mode in
                Text(mode.title).tag(mode.rawValue)
            }
        }
        Picker("Haptics", selection: $haptics) {
            ForEach(DesignHaptics.allCases) { mode in
                Text(mode.title).tag(mode.rawValue)
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var readerReduceMotion = false
    @Entry var designAccent: DesignAccent = .system
    #if DEBUG
    @Entry var feedbackObserver: ((DesignFeedback) -> Void)?
    #endif
}

private struct DesignEnvironmentModifier: ViewModifier {
    let overrideAccentRaw: String?
    @AppStorage("design.accent") private var storedAccent = DesignAccent.system.rawValue
    @AppStorage("design.motion") private var motionRaw = DesignMotion.system.rawValue
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var activeAccent: DesignAccent {
        DesignAccent(rawValue: overrideAccentRaw ?? storedAccent) ?? .system
    }

    private var disableMotion: Bool {
        (DesignMotion(rawValue: motionRaw) ?? .system).disablesAnimations(systemReduced: systemReduceMotion)
    }

    func body(content: Content) -> some View {
        content
            .tint(activeAccent.windowTint)
            .environment(\.designAccent, activeAccent)
            .environment(\.readerReduceMotion, disableMotion)
            .transaction { transaction in
                if disableMotion {
                    transaction.disablesAnimations = true
                }
            }
    }
}

private struct DesignHapticModifier<T: Equatable>: ViewModifier {
    #if DEBUG
    @Environment(\.feedbackObserver) private var observer
    #endif
    let kind: DesignFeedback
    let trigger: T
    @AppStorage("design.haptics") private var hapticsRaw = DesignHaptics.standard.rawValue

    private var mode: DesignHaptics {
        DesignHaptics(rawValue: hapticsRaw) ?? .standard
    }

    private var feedback: SensoryFeedback {
        switch (kind, mode) {
        case (.lightImpact, .enhanced): .impact(weight: .medium)
        case (.lightImpact, _): .impact(weight: .light)
        case (.success, _): .success
        case (.warning, _): .warning
        case (.error, _): .error
        }
    }

    func body(content: Content) -> some View {
        content.sensoryFeedback(trigger: trigger) { _, _ in
            guard mode != .off else { return nil }
            #if DEBUG
            observer?(kind)
            #endif
            return feedback
        }
    }
}

extension View {
    func designEnvironment(overrideAccentRaw: String? = nil) -> some View {
        modifier(DesignEnvironmentModifier(overrideAccentRaw: overrideAccentRaw))
    }

    func designHaptic<T: Equatable>(_ kind: DesignFeedback, trigger: T) -> some View {
        modifier(DesignHapticModifier(kind: kind, trigger: trigger))
    }

    @ViewBuilder
    func designPrimaryAction() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
        #else
        self.buttonStyle(.borderedProminent)
        #endif
    }

    @ViewBuilder
    func designSecondaryAction() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
        #else
        self.buttonStyle(.bordered)
        #endif
    }

    @ViewBuilder
    func designChoicePicker(accessibilitySize: Bool) -> some View {
        if accessibilitySize {
            self.pickerStyle(.menu)
        } else {
            // A Swift 6.4 toolchain can still target a simulator SDK with SwiftUI 7.
            #if compiler(>=6.4) && canImport(SwiftUI, _version: 8.0)
            if #available(iOS 27, *) {
                self.pickerStyle(.tabs)
            } else {
                self.pickerStyle(.segmented)
            }
            #else
            self.pickerStyle(.segmented)
            #endif
        }
    }

    func readerBarBackground(reduceTransparency: Bool) -> some View {
        background(reduceTransparency ? AnyShapeStyle(Color(.systemBackground)) : AnyShapeStyle(.bar))
    }

    func designFormContainer(maxWidth: CGFloat = DesignMetrics.formMaxWidth) -> some View {
        self
            .frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
    }
}
