import XCTest

/// Runs the whole path in the simulator. tools/test.sh starts a receiver for it, then checks the database.
final class SyncTests: XCTestCase {
    func testSync() {
        continueAfterFailure = false
        sync(add: 2500, others: true, tap: true, expect: "2500 added")
        // After the first time, opening the app is enough.
        sync(add: 0, expect: "Nothing new")
        sync(add: 3, delete: true, expect: "3 added, 1 deleted")
        garmin()
    }

    private func sync(add: Int, others: Bool = false, tap: Bool = false, delete: Bool = false, expect: String) {
        let app = XCUIApplication(), env = ProcessInfo.processInfo.environment
        app.launchEnvironment = ["VIBE_URL": env["VIBE_URL"]!, "VIBE_KEY": env["VIBE_KEY"]!, "TEST_ADD": "\(add)", "TEST_GARMIN": env["VIBE_GARMIN"]!]
        if delete { app.launchEnvironment["TEST_DELETE"] = "1" }
        if others { app.launchEnvironment["TEST_OTHERS"] = "1" }
        app.launch()
        if tap { app.buttons["Sync now"].tap() }
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH %@", expect)).firstMatch
        let end = Date.now.addingTimeInterval(120)
        while Date.now < end {
            if app.buttons["Sync now"].exists, row.exists { return shoot(app) }
            for title in ["Turn On All", "Allow"] {
                let b = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
                if b.exists, b.isHittable, b.isEnabled { b.tap() }
            }
            usleep(300_000)
        }
        shoot(app)
        XCTFail("expected \(expect). \(app.debugDescription)")
    }
    /// A pretend Garmin, tools/fake_garmin.py: its page signs itself in after a tap.
    private func garmin() {
        let app = XCUIApplication()
        app.buttons["Settings"].tap()
        app.buttons["Connect Garmin"].tap()
        let sign = app.webViews.buttons["Sign in"]
        XCTAssert(sign.waitForExistence(timeout: 30))
        // The sheet may still be sliding up, and a tap can miss.
        for _ in 0..<5 where sign.exists { sign.tap(); _ = sign.waitForNonExistence(timeout: 5) }
        XCTAssert(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Up to date'")).firstMatch.waitForExistence(timeout: 180), app.debugDescription)
        shoot(app)
    }
    private func shoot(_ app: XCUIApplication) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.lifetime = .keepAlways; add(a)
    }
}
