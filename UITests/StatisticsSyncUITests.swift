import XCTest

/// Both media screens use the reading dashboard. Exercise identical navigation,
/// date ranges, charts and episode metrics on an iPhone and iPad.
@MainActor struct MediaStatisticsScreen {
    enum Medium: String { case video, podcast }
    let app: XCUIApplication
    let medium: Medium

    private var prefix: String { medium.rawValue + "-" }
    private var details: XCUIElement { app.collectionViews[prefix + "episode-details"].firstMatch }
    var done: XCUIElement { app.buttons[prefix + "statistics-done"].firstMatch }

    private func text(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", label)).firstMatch
    }

    private func reveal(_ element: XCUIElement, scrollingUp: Bool = false) {
        for _ in 0..<8 {
            if element.exists && element.isHittable { return }
            // Use short drags inside the sheet so a flick cannot skip an entire
            // section or dismiss the sheet while returning to the picker.
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: scrollingUp ? 0.4 : 0.6))
            let offset = min(240, app.frame.height * 0.24) * (scrollingUp ? 1 : -1)
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: offset)),
                        withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        XCTAssertTrue(element.exists && element.isHittable, "Couldn't reach \(element)")
    }

    func verifyOverviewAndTrends(capture: (XCUIApplication, String) -> Void) {
        let tabs = app.segmentedControls.buttons
        XCTAssertTrue(app.navigationBars[medium.rawValue.capitalized + " statistics"].waitForExistence(timeout: 8))
        XCTAssertTrue(tabs["Overview"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(tabs["Overview"].firstMatch.isSelected)
        let sync = app.switches[prefix + "statistics-icloud"].firstMatch
        XCTAssertTrue(sync.waitForExistence(timeout: 5))
        XCTAssertTrue(sync.isEnabled)
        XCTAssertEqual(sync.value as? String, "0")
        XCTAssertFalse(app.switches[prefix + "staff-interactions"].firstMatch.exists)
        let verb = medium == .video ? "watching" : "listening"
        XCTAssertTrue(text("Today").waitForExistence(timeout: 5))
        XCTAssertTrue(text(verb + " time").waitForExistence(timeout: 5))
        XCTAssertTrue(text("Word taps").waitForExistence(timeout: 5))
        capture(app, prefix + "statistics-today")
        reveal(text(verb + " timeline"))
        reveal(text(verb + " streak"))
        reveal(app.sliders[prefix + "streak-goal"].firstMatch)
        reveal(text("Set exact goal"))
        capture(app, prefix + "statistics-goal")
        verifyAllTimeSection()
        reveal(text("Last 16 weeks"))
        reveal(text("Time by weekday"))
        capture(app, prefix + "statistics-history")
        let trends = tabs["Trends"].firstMatch
        reveal(trends, scrollingUp: true)
        trends.tap()
        let title = text("Daily " + verb + " time")
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(tabs["30 days"].firstMatch.isSelected)
        capture(app, prefix + "statistics-trends")
        for days in [7, 14, 90] {
            let period = tabs["\(days) days"].firstMatch
            period.tap()
            XCTAssertTrue(period.isSelected)
            XCTAssertTrue(title.exists)
        }
    }

    func verifyAllTimeSection() {
        reveal(text("All time"))
    }

    func showEpisodes() {
        let episodes = app.segmentedControls.buttons["Episodes"].firstMatch
        XCTAssertTrue(episodes.waitForExistence(timeout: 8))
        episodes.tap()
    }

    func openEpisode(current: Bool, titled title: String) {
        showEpisodes()
        let episode = app.buttons[prefix + (current ? "current-episode" : "recent-episode")].firstMatch
        XCTAssertTrue(episode.waitForExistence(timeout: 8))
        XCTAssertTrue(episode.label.contains(title), episode.label)
        episode.tap()
        XCTAssertTrue(details.waitForExistence(timeout: 5))
    }

    func value(_ name: String) throws -> String {
        let row = details.descendants(matching: .any)[prefix + "episode-" + name].firstMatch
        // Compact windows can lazily create the interaction rows below the fold.
        for _ in 0..<4 {
            if row.exists { break }
            let start = details.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.75))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -details.frame.height * 0.33)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(row.exists, "Missing episode statistic \(name)")
        return try XCTUnwrap(row.value as? String, "Missing value for \(name)")
    }

    func seconds(_ name: String) throws -> Int {
        let text = try value(name)
        let parts = text.split(separator: ":").compactMap { Int($0) }
        XCTAssertEqual(parts.count, 3, text)
        return parts.reduce(0) { $0 * 60 + $1 }
    }
}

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
