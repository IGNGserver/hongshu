import SwiftUI
import XCTest

@testable import Hongshu

final class ThemeTests: XCTestCase {
    func testDefaultAndLegacyOverrides() {
        XCTAssertEqual(DesignAccent.resolve("system"), HongshuTheme.brand)
        XCTAssertEqual(DesignAccent.resolve("unknown"), HongshuTheme.brand)
        XCTAssertNil(DesignAccent.system.windowTint)
        for choice in DesignAccent.allCases where choice != .system {
            XCTAssertEqual(DesignAccent.resolve(choice.rawValue), choice.color)
            XCTAssertEqual(choice.windowTint, choice.color)
            let theme = HongshuTheme(scheme: .light, accent: choice)
            XCTAssertEqual(theme.outgoing, choice.color)
            XCTAssertEqual(theme.unread, choice.color)
        }
        let defaultTheme = HongshuTheme(scheme: .light, accent: .system)
        XCTAssertEqual(defaultTheme.outgoing, HongshuTheme.brand)
        XCTAssertEqual(defaultTheme.unread, HongshuTheme.brand)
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
            for (background, foreground) in [(theme.outgoing, theme.onAccent),
                                             (theme.pressed, theme.onAccent),
                                             (theme.incoming, theme.onIncoming)] {
                let a = luminance(background)
                let b = luminance(foreground)
                XCTAssertGreaterThan((max(a, b) + 0.05) / (min(a, b) + 0.05), 4.5)
            }
        }
    }

    func testDynamicButtonMetricsRemainAccessible() {
        XCTAssertGreaterThanOrEqual(DesignMetrics.primaryActionHeight, 50)
        XCTAssertGreaterThanOrEqual(DesignMetrics.secondaryActionHeight, 46)
        XCTAssertGreaterThanOrEqual(DesignMetrics.minimumHitSize, 44)
    }

    func testProbeAndSignInAreMutuallyExclusive() {
        var state = ConnectionPresentation()
        state.origin = "invalid"
        XCTAssertFalse(state.begin(.testing, hasPassword: false))
        state.origin = "https://hub.example.com"
        XCTAssertTrue(state.begin(.testing, hasPassword: false))
        XCTAssertEqual(state.operation, .testing)
        XCTAssertFalse(state.begin(.signingIn, hasPassword: true))
        state.finish()
        XCTAssertEqual(state.probe, .reachable)
        XCTAssertTrue(state.begin(.signingIn, hasPassword: true))
        XCTAssertFalse(state.begin(.testing, hasPassword: false))
        state.finish(error: .invalidPassword)
        XCTAssertEqual(state.signInError, .invalidPassword)
        XCTAssertEqual(state.probe, .reachable)
    }

    func testProbeInvalidationAndFailure() {
        var state = ConnectionPresentation()
        state.origin = "https://hub.example.com"
        XCTAssertTrue(state.begin(.testing, hasPassword: false))
        state.finish()
        state.origin = "https://other.example.com"
        XCTAssertEqual(state.probe, .idle)
        XCTAssertTrue(state.begin(.testing, hasPassword: false))
        state.finish()
        XCTAssertTrue(state.begin(.testing, hasPassword: false))
        XCTAssertEqual(state.probe, .idle)
        state.finish(error: .trust)
        XCTAssertEqual(state.probe, .failed(.trust))
        XCTAssertEqual(state.operation, .idle)
    }

    func testSignInDoesNotRequireSuccessfulProbe() {
        var state = ConnectionPresentation()
        state.origin = "https://hub.example.com"
        XCTAssertFalse(state.begin(.signingIn, hasPassword: false))
        XCTAssertTrue(state.begin(.signingIn, hasPassword: true))
        XCTAssertEqual(state.operation, .signingIn)
        state.cancel()
        XCTAssertEqual(state.operation, .idle)
        XCTAssertEqual(state.probe, .idle)
        XCTAssertNil(state.signInError)
    }
}
