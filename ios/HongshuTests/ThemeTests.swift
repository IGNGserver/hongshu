import SwiftUI
import XCTest

@testable import Hongshu

final class ThemeTests: XCTestCase {
    func testDefaultAndLegacyOverrides() {
        XCTAssertEqual(DesignAccent.resolve("system"), HongshuTheme.brand)
        XCTAssertEqual(DesignAccent.resolve("unknown"), HongshuTheme.brand)
        for choice in DesignAccent.allCases where choice != .system {
            XCTAssertEqual(DesignAccent.resolve(choice.rawValue), choice.color)
        }
    }

    @MainActor
    func testCatalogAndBubbleContrast() throws {
        XCTAssertNotNil(UIColor(named: "AccentColor"))
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            let theme = HongshuTheme(scheme: scheme)
            let fill = theme.outgoing.resolve(in: environment)
            let expected: [Float] = scheme == .light ? [11, 87, 208] : [168, 199, 250]
            for (actual, channel) in zip([fill.red, fill.green, fill.blue], expected) {
                XCTAssertEqual(actual * 255, channel, accuracy: 1)
            }
            func luminance(_ color: Color) -> Float {
                let rgb = color.resolve(in: environment)
                return 0.2126 * rgb.linearRed + 0.7152 * rgb.linearGreen + 0.0722 * rgb.linearBlue
            }
            for background in [theme.outgoing, theme.pressed] {
                let a = luminance(background)
                let b = luminance(theme.onAccent)
                XCTAssertGreaterThan((max(a, b) + 0.05) / (min(a, b) + 0.05), 4.5)
            }
        }
    }
}
