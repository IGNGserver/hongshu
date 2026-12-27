import SwiftUI

struct HongshuTheme {
    let scheme: ColorScheme
    let accentChoice: DesignAccent

    init(scheme: ColorScheme, accent: DesignAccent = .system) {
        self.scheme = scheme
        self.accentChoice = accent
    }

    private func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        let v = scheme == .dark ? dark : light
        return Color(.sRGB, red: Double((v >> 16) & 255) / 255,
                     green: Double((v >> 8) & 255) / 255,
                     blue: Double(v & 255) / 255, opacity: 1)
    }
    static var brand: Color { Color("AccentColor", bundle: .main) }
    var accent: Color { accentChoice.resolvedColor }
    var pressed: Color { pair(0x286BD6, 0x95B5E9) }
    var container: Color { pair(0xD3E3FD, 0x004A77) }
    var onContainer: Color { pair(0x041E49, 0xC2E7FF) }
    var onAccent: Color {
        accentChoice == .system ? pair(0xFFFFFF, 0x062E6F) : .white
    }
    var subtle: Color { pair(0xE2EBF9, 0x232933) }
    var incoming: Color { Color(uiColor: .secondarySystemBackground) }
    var onIncoming: Color { Color(uiColor: .label) }
    var outgoing: Color { accent }
    var unread: Color { accent }
    var destructive: Color { pair(0xBA1A1A, 0xFFB4AB) }
    var pending: Color { pair(0x865200, 0xFFD38A) }
    var success: Color { pair(0x146C43, 0x80DCA8) }
}
