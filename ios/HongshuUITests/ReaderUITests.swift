#if DEBUG && targetEnvironment(simulator)
import XCTest

final class ReaderUITests: XCTestCase {
    // XCUI derives dimensions from screen coordinates. Allow a few units
    // of floating-point rounding at the minimum, far below one pixel.
    private func meetsMinimum(_ dimension: CGFloat) -> Bool {
        let minimum: CGFloat = 44
        return dimension.isFinite && dimension >= minimum - 16 * minimum.ulp
    }

    func testMinimumHitSizeOnlyToleratesFloatingPointNoise() {
        XCTAssertTrue(meetsMinimum(43.99999999999997))
        XCTAssertTrue(meetsMinimum(44))
        XCTAssertFalse(meetsMinimum(43.999999))
        XCTAssertFalse(meetsMinimum(44 - 1.0 / 3))
    }

    private struct Fixture: Decodable {
        let port: UInt16
        let password: String
    }

    @MainActor
    private func focusAndType(_ field: XCUIElement, text: String, in app: XCUIApplication) {
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        for _ in 0..<4 {
            field.tap()
            let onboarding = app.buttons["Continue"]
            if onboarding.exists && onboarding.isHittable {
                onboarding.tap()
                field.tap()
            }
            let expectation = XCTNSPredicateExpectation(predicate: focused, object: field)
            if XCTWaiter.wait(for: [expectation], timeout: 3) == .completed {
                break
            }
        }
        field.typeText(text)
    }

    @MainActor
    func testReadAndCopyOnDisposableHub() throws {
        guard let url = Bundle(for: ReaderUITests.self).url(forResource: "Loopback", withExtension: "json") else {
            throw XCTSkip("Run bash ios/ci.sh with a disposable simulator and Hub")
        }
        continueAfterFailure = false
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let app = XCUIApplication()
        // The preceding hosted XCTest bundle also launches Hongshu. Let that
        // process finish before asking XCTest to launch with the UI fixture.
        if !app.wait(for: .notRunning, timeout: 5) {
            app.terminate()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 30), "XCTest host did not exit")
        }
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["HONGSHU_UI_PORT"] = String(fixture.port)
        app.launchEnvironment["HONGSHU_UI_PASSWORD"] = fixture.password
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))

        // Never send a password through XCUIElement.typeText or the pasteboard.
        let connect = app.buttons["fixture.connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 15))
        let origin = app.textFields["login.origin"]
        XCTAssertTrue(origin.exists)
        let probe = app.buttons["login.test"]
        XCTAssertTrue(probe.waitForExistence(timeout: 5))
        XCTAssertFalse(probe.isEnabled)
        XCTAssertTrue(meetsMinimum(probe.frame.height))
        focusAndType(origin, text: "http://127.0.0.1:\(fixture.port)", in: app)
        let enabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == true"),
            object: probe
        )
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed)
        if !probe.isHittable { app.swipeUp() }
        probe.tap()
        let feedback = app.descendants(matching: .any)["login.status"].firstMatch
        XCTAssertTrue(feedback.waitForExistence(timeout: 10))
        XCTAssertTrue(feedback.label.contains("The Hub is reachable."))
        focusAndType(origin, text: "/", in: app)
        XCTAssertTrue(feedback.waitForNonExistence(timeout: 5))
        if !connect.isHittable { app.swipeDown() }
        connect.tap()

        let results = app.buttons.matching(identifier: "result.open")
        let normal = results.matching(NSPredicate(format: "label CONTAINS %@", "DEMO")).firstMatch
        XCTAssertTrue(normal.waitForExistence(timeout: 20))
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        XCTAssertEqual(results.count, 2)
        XCTAssertFalse(results.element(boundBy: 0).label.contains("Your code is"))
        XCTAssertFalse(app.buttons["thread.actions"].exists)

        let copy = app.buttons["code.copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 8))
        XCTAssertTrue(meetsMinimum(copy.frame.height))
        XCTAssertFalse(normal.label.isEmpty)
        copy.tap()
        XCTAssertTrue(app.buttons["code.copied"].waitForExistence(timeout: 8))
        XCTAssertTrue(copy.waitForExistence(timeout: 6))
        XCTAssertTrue(normal.exists)
        XCTAssertTrue(normal.isHittable)
        XCTAssertFalse(app.buttons["thread.actions"].exists)

        let filter = app.buttons["filters.open"].firstMatch
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        filter.tap()
        // System UIMenu may either forward the SwiftUI identifier or expose a
        // button inside the context-menu collection view without sidebar IDs.
        let identifiedCodes = app.descendants(matching: .any)["filters.category.otp"].firstMatch
        let codesOnly: XCUIElement
        if identifiedCodes.waitForExistence(timeout: 3) {
            codesOnly = identifiedCodes
        } else {
            codesOnly = app.collectionViews.buttons.matching(NSPredicate(
                format: "(label == %@ OR label BEGINSWITH %@) AND identifier != %@ AND identifier != %@",
                "Codes", "Codes,", "sidebar.codes", "sidebar.category.otp"
            )).firstMatch
            XCTAssertTrue(codesOnly.waitForExistence(timeout: 8))
        }
        XCTAssertFalse(codesOnly.label.contains("Total messages"))
        XCTAssertEqual(codesOnly.label, "Codes, messages: 1")
        XCTAssertTrue(codesOnly.isHittable)
        codesOnly.tap()
        XCTAssertTrue(normal.waitForNonExistence(timeout: 10))
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        XCTAssertEqual(results.count, 1)

        let clear = app.buttons["filters.clear"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        XCTAssertTrue(normal.waitForExistence(timeout: 10))

        filter.tap()
        let menu = app.descendants(matching: .any)
        let edit = menu.matching(NSPredicate(
            format: "identifier == %@ OR label BEGINSWITH %@", "filters.editSender", "Sender"
        )).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        let sender = app.textFields["filters.sender"]
        XCTAssertTrue(sender.waitForExistence(timeout: 5))
        focusAndType(sender, text: "DEMO", in: app)
        let cancel = app.buttons["filters.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertTrue(normal.waitForExistence(timeout: 5))
        XCTAssertEqual(results.count, 2)

        normal.tap()
        XCTAssertTrue(app.buttons["thread.actions"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "message.info").count, 0)
        XCTAssertTrue(app.buttons["thread.header"].exists)

        let bubbles = app.descendants(matching: .any).matching(identifier: "message.bubble")
        XCTAssertTrue(bubbles.firstMatch.waitForExistence(timeout: 10))
        // One sender spans Home (+12025550101) and Work (+12025550102). Both lines are in the same thread.
        XCTAssertEqual(bubbles.count, 3)
        let expectedLines = ["+12025550101", "+12025550102", "+12025550101"]
        // Repeat the last incoming row to also exercise its blank trailing area.
        for (index, tapBlankArea) in [(0, false), (1, false), (2, false), (2, true)] {
            let item = bubbles.element(boundBy: index)
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            let frame = item.frame
            XCTAssertTrue(meetsMinimum(frame.width), "Bubble width below 44 pt: \(frame.width)")
            XCTAssertTrue(meetsMinimum(frame.height), "Bubble height below 44 pt: \(frame.height)")
            if index == 0 {
                // H1: Ordinary message bubble surface directly presents Hongshu's context menu.
                item.press(forDuration: 1.0)
                let copyText = app.buttons["Copy text"].firstMatch
                XCTAssertTrue(copyText.waitForExistence(timeout: 5))
                let detailsAction = app.buttons["Message details"].firstMatch
                XCTAssertTrue(detailsAction.exists)
                detailsAction.tap()
            } else if tapBlankArea {
                item.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                    .withOffset(CGVector(dx: 12, dy: 0)).tap()
            } else {
                item.tap()
            }
            let done = app.buttons["details.close"]
            XCTAssertTrue(done.waitForExistence(timeout: 8))
            let lineDetail = app.descendants(matching: .any)["details.line"].firstMatch
            XCTAssertTrue(lineDetail.waitForExistence(timeout: 5))
            let expected = expectedLines[index]
            let lineValue = (lineDetail.value as? String) ?? ""
            XCTAssertTrue(
                lineDetail.label.contains(expected) || lineValue.contains(expected),
                "Expected line \(expected), got label='\(lineDetail.label)' value='\(lineValue)'"
            )
            done.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        }
        XCTAssertTrue(app.buttons["thread.actions"].waitForExistence(timeout: 8))
    }
}
#endif
