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
        XCTAssertTrue(app.textFields["login.origin"].exists)
        connect.tap()

        let results = app.buttons.matching(identifier: "result.open")
        let normal = results.matching(NSPredicate(format: "label CONTAINS %@", "DEMO")).firstMatch
        XCTAssertTrue(normal.waitForExistence(timeout: 20))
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
        let sender = app.textFields["filters.sender"]
        XCTAssertTrue(sender.waitForExistence(timeout: 5))
        sender.tap()
        let cancel = app.buttons["filters.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertTrue(normal.waitForExistence(timeout: 5))
        normal.tap()
        XCTAssertTrue(app.buttons["thread.actions"].waitForExistence(timeout: 10))
        let details = app.buttons.matching(identifier: "message.info")
        XCTAssertTrue(details.firstMatch.waitForExistence(timeout: 10))
        // One sender spans Home and Work. Both lines are in the same thread.
        XCTAssertEqual(details.count, 3)
        XCTAssertTrue(app.buttons["thread.header"].exists)
        XCTAssertGreaterThanOrEqual(details.firstMatch.frame.height, 44)
        details.firstMatch.tap()
        let done = app.buttons["details.close"]
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        done.tap()
        XCTAssertTrue(app.buttons["thread.actions"].waitForExistence(timeout: 8))
    }
}
#endif
