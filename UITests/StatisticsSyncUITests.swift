import XCTest

final class StatisticsSyncUITests: XCTestCase {
    #if targetEnvironment(simulator)
    @MainActor func testStoreStatisticsOverviewAndStreak() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SEIUN_STORE_STATISTICS"] == "1")
        continueAfterFailure = false
        let app = XCUIApplication()
        let device = XCUIDevice.shared
        if let hinge = device.hinge {
            hinge.angle = .pi
            device.orientation = .landscapeLeft
            addTeardownBlock { @MainActor in
                hinge.angle = 0
                XCUIDevice.shared.orientation = .portrait
            }
        } else {
            device.orientation = .portrait
        }
        app.launchEnvironment["HOSHI_UI_TESTING_STATISTICS"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_STATISTICS_STORE"] = "1"
        app.launchArguments += ["-statistics.dayResetHour", "0"]
        app.launch()
        func captureStatistics(_ name: String) {
            capture(app, name)
            // XCTest rounds the inner panel down by one pixel. Allow simctl to capture
            // the native primary-1 display while the same frame is still on screen.
            if device.hinge != nil {
                XCTContext.runActivity(named: "Native display " + name) { _ in
                    Thread.sleep(forTimeInterval: 4)
                }
            }
        }
        let statistics = app.buttons["Statistics"].firstMatch
        XCTAssertTrue(statistics.waitForExistence(timeout: 15))
        statistics.tap()
        let total = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "42m 36s")).firstMatch
        XCTAssertTrue(total.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Timeline"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Looked up more than once"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(app.frame.height, app.frame.width)
        let streak = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "108-day streak")).firstMatch
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let tablet = app.frame.height > 1100
        func align(_ target: XCUIElement, belowBar margin: CGFloat) {
            let size = app.frame.size
            for _ in 0..<7 {
                let bar = app.navigationBars.firstMatch.frame
                let delta = target.exists ? target.frame.minY - bar.maxY - margin : size.height / 2
                if abs(delta) <= 12 { break }
                // Stay away from the tab bar and the adjustable goal, including on the rotated Duo.
                let y = size.height * (delta > 0 ? 0.62 : 0.28)
                let amount = min(max(delta, -size.height * 0.4), size.height * 0.44)
                let start = origin.withOffset(CGVector(dx: tablet ? 12 : size.width * 0.36, dy: y))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -amount)),
                            withVelocity: .slow, thenHoldForDuration: 0.3)
            }
            Thread.sleep(forTimeInterval: 1.5) // Let the scroll indicator fade.
            XCTAssertTrue(target.isHittable, target.debugDescription)
        }
        if !tablet && device.hinge == nil { align(total, belowBar: 0) }
        captureStatistics("07-Statistics-Overview")
        if tablet {
            align(streak, belowBar: 58)
        } else {
            XCTAssertTrue(streak.waitForExistence(timeout: 5))
            // Perform the drag on the upright cover. XCTest sends rotated panel
            // coordinates for the inner display when the Duo is turned sideways.
            if let hinge = device.hinge {
                hinge.angle = 0
                device.orientation = .portrait
                XCTAssertTrue(app.wait(for: \.frame, toEqual: CGRect(x: 0, y: 0, width: 466, height: 678), timeout: 8))
            }
            align(app.staticTexts["All time"].firstMatch, belowBar: 0)
            if let hinge = device.hinge {
                hinge.angle = .pi
                device.orientation = .landscapeLeft
                XCTAssertTrue(app.wait(for: \.frame, toEqual: CGRect(x: 0, y: 0, width: 669, height: 951), timeout: 8))
                Thread.sleep(forTimeInterval: 1.5)
            }
        }
        XCTAssertTrue(app.staticTexts["Last 16 weeks"].firstMatch.isHittable)
        XCTAssertTrue(app.staticTexts["Time by weekday"].firstMatch.isHittable)
        captureStatistics("08-Statistics-History")
    }
    #endif

    @MainActor func testSyncedActivityStreakControlsRetainedHistoryAndTrends() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING_STATISTICS"] = "1"
        app.launch()
        XCUIDevice.shared.orientation = .portrait
        let readingTime = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "9m 17s")).firstMatch
        XCTAssertTrue(readingTime.waitForExistence(timeout: 15), app.debugDescription)
        capture(app, "statistics-synced-today")
        let catWord = app.staticTexts["猫"].firstMatch
        for _ in 0..<4 { if catWord.exists { break }; app.swipeUp() }
        XCTAssertTrue(catWord.waitForExistence(timeout: 5), app.debugDescription)
        let reset = app.buttons["statistics-day-reset"]
        for _ in 0..<6 { if reset.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(reset.isHittable, app.debugDescription)
        func selectResetHour(_ time: String) {
            reset.tap()
            let hour = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", time, "AM")).firstMatch
            XCTAssertTrue(hour.waitForExistence(timeout: 5), app.debugDescription)
            hour.tap()
            XCTAssertTrue(reset.label.contains(time) || (reset.value as? String)?.contains(time) == true, reset.debugDescription)
        }
        selectResetHour("4:00")
        XCTAssertTrue(app.descendants(matching: .any)["statistics-time-zone"].exists)
        capture(app, "statistics-streak-settings")
        // The fixture uses a 3 AM day boundary. Between 3 and 4 AM a 4 AM
        // reset correctly makes Trends end on the preceding reading day.
        selectResetHour("3:00")
        let history = app.staticTexts["Retained reading history"].firstMatch
        for _ in 0..<12 { if history.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(history.isHittable, app.debugDescription)
        history.tap()
        XCTAssertTrue(app.staticTexts["Not on this device"].waitForExistence(timeout: 5))
        capture(app, "statistics-retained-history")
        if app.frame.width > 600 {
            XCUIDevice.shared.orientation = .landscapeLeft
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.frame.width > app.frame.height }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed)
            XCTAssertTrue(app.staticTexts["Not on this device"].isHittable)
            capture(app, "statistics-retained-history-landscape")
            XCUIDevice.shared.orientation = .portrait
        }
        let navBack = app.navigationBars.buttons.firstMatch
        if navBack.exists {
            navBack.tap()
        } else if app.buttons["Back"].firstMatch.exists {
            app.buttons["Back"].firstMatch.tap()
        } else {
            app.buttons["Statistics"].firstMatch.tap()
        }
        let trends = app.segmentedControls.buttons["Trends"]
        for _ in 0..<12 { if trends.isHittable { break }; app.swipeDown() }
        XCTAssertTrue(trends.isHittable, app.debugDescription)
        trends.tap()
        XCTAssertTrue(app.staticTexts["Daily reading time"].waitForExistence(timeout: 5))
        XCTAssertTrue(readingTime.waitForExistence(timeout: 5), app.debugDescription)
        capture(app, "statistics-trends")
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
