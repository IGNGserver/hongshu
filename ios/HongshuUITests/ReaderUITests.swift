#if DEBUG && targetEnvironment(simulator)
import XCTest

final class ReaderUITests: XCTestCase {
    private struct Fixture: Decodable {
        let port: UInt16
        let password: String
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
        XCTAssertGreaterThanOrEqual(probe.frame.height, 44)
        origin.tap()
        origin.typeText("http://127.0.0.1:\(fixture.port)")
        XCTAssertTrue(probe.isEnabled)
        if !probe.isHittable { app.swipeUp() }
        probe.tap()
        let feedback = app.descendants(matching: .any)["login.status"].firstMatch
        XCTAssertTrue(feedback.waitForExistence(timeout: 10))
        XCTAssertTrue(feedback.label.contains("The Hub is reachable."))
        origin.tap()
        origin.typeText("/")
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
        XCTAssertGreaterThanOrEqual(copy.frame.height, 44)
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
        // A system menu can expose a UIAction by its visible title without
        // forwarding the SwiftUI identifier. The suffix is the optional total.
        // Neither the Codes shortcut nor the iPad sidebar has this title.
        let menu = app.descendants(matching: .any)
        let codesOnly = menu.matching(NSPredicate(
            format: "label BEGINSWITH %@", "Filter code messages"
        )).firstMatch
        XCTAssertTrue(codesOnly.waitForExistence(timeout: 10))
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
        let edit = menu.matching(NSPredicate(
            format: "identifier == %@ OR label BEGINSWITH %@", "filters.editSender", "Exact sender"
        )).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        let sender = app.textFields["filters.sender"]
        XCTAssertTrue(sender.waitForExistence(timeout: 5))
        sender.tap()
        sender.typeText("DEMO")
        let cancel = app.buttons["filters.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertTrue(normal.waitForExistence(timeout: 5))
        XCTAssertEqual(results.count, 2)
        normal.tap()
        XCTAssertTrue(app.buttons["thread.actions"].waitForExistence(timeout: 10))
        let details = app.buttons.matching(identifier: "message.info")
        XCTAssertTrue(details.firstMatch.waitForExistence(timeout: 10))
        // One sender spans Home and Work. Both lines are in the same thread.
        XCTAssertEqual(details.count, 3)
        XCTAssertTrue(app.buttons["thread.header"].exists)
        XCTAssertGreaterThanOrEqual(details.firstMatch.frame.height, 44)
        for index in 0..<3 {
            let item = details.element(boundBy: index)
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            XCTAssertGreaterThanOrEqual(item.frame.height, 44)
            item.tap()
            let done = app.buttons["details.close"]
            XCTAssertTrue(done.waitForExistence(timeout: 8))
            done.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        }
        XCTAssertTrue(app.buttons["thread.actions"].waitForExistence(timeout: 8))
    }
}
#endif
