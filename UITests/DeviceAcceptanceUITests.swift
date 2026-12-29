import XCTest

/// The podcast features as a reader uses them, with Apple's speech model, the lock screen and a
/// real iCloud account. Runs on a device with TEST_RUNNER_HOSHI_DEVICE_ACCEPTANCE=1 for xcodebuild,
/// in a build that carries the welcome samples. Players are muted in UI tests.
final class DeviceAcceptanceUITests: XCTestCase {
    @MainActor func testARecordingIsTranscribedHeardOnTheLockScreenAndBackedUp() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HOSHI_DEVICE_ACCEPTANCE"] == "1", "Runs on a device, on request.")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_DEVICE_ACCEPTANCE"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["Seiun device test"].waitForExistence(timeout: 20),
                      "Refusing to run against a personal library.")
        XCTAssertTrue(app.staticTexts["Welcome to Seiun"].firstMatch.waitForExistence(timeout: 15))

        let readAlong = app.buttons["local-podcast-read-along"]
        if !readAlong.waitForExistence(timeout: 2) {
            app.buttons["local-podcast-transcribe"].tap()
            XCTAssertTrue(readAlong.waitForExistence(timeout: 300), "The recording was not transcribed.")
        }
        readAlong.tap()
        XCTAssertTrue(app.webViews["podcast-transcript-lines"].waitForExistence(timeout: 10))
        capture(app, "device-transcript")
        app.navigationBars.buttons["Close"].firstMatch.tap()

        app.buttons["local-podcast-play"].tap()
        let toggle = app.buttons["podcast-play-pause"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        let playing = NSPredicate(format: "label == 'Pause'")
        wait(for: [expectation(for: playing, evaluatedWith: toggle)], timeout: 10)
        let before = percent(app)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 8)
        // The cover sheet is the lock screen without the lock, with the same player on it.
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        system.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.002))
            .press(forDuration: 0.05, thenDragTo: system.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.8)))
        let title = system.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Welcome to Seiun'")).firstMatch
        let shown = title.waitForExistence(timeout: 5)
        let pause = system.buttons["Pause"].firstMatch
        let paused = pause.waitForExistence(timeout: 2)
        if shown && paused { pause.tap() }
        app.activate()
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        let after = percent(app)
        print("DEVICE played from \(before)% to \(after)% in the background; title on the lock screen: \(shown), pause button: \(paused)")
        XCTAssertGreaterThan(after - before, 20, "Playback stopped in the background.")
        XCTAssertTrue(shown, "The lock screen does not name the recording.")
        XCTAssertTrue(paused, "The lock screen has no pause button.")
        XCTAssertEqual(toggle.label, "Play", "Pause on the lock screen did not pause the recording.")

        let more = app.buttons.matching(identifier: "local-podcast-more")
        XCTAssertEqual(more.count, 1)
        let backedUpBefore = app.descendants(matching: .any)["local-podcast-backed-up"].firstMatch
        XCTAssertFalse(backedUpBefore.exists)
        more.element.tap()
        app.buttons["Back up to iCloud"].tap()
        let backedUp = app.descendants(matching: .any)["local-podcast-backed-up"].firstMatch
        XCTAssertTrue(backedUp.waitForExistence(timeout: 90), "The recording was not backed up.")
        capture(app, "device-backed-up")
        XCTAssertEqual(more.count, 1)
        more.element.tap()
        app.buttons["Remove backup"].tap()
        let confirm = app.alerts["Remove this backup?"].buttons["Remove backup"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(backedUp.waitForNonExistence(timeout: 60), "The backup was not removed.")
        // The badge disappears as soon as removal starts. Wait for the completed
        // state before allowing the test host to terminate.
        more.element.tap()
        XCTAssertTrue(app.buttons["Back up to iCloud"].waitForExistence(timeout: 60),
                      "The sample did not return to its unbacked state.")
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    @MainActor private func percent(_ app: XCUIApplication) -> CGFloat {
        // A localized accessibility value may be seconds with fractional digits.
        let fraction = app.sliders["Playback position"].firstMatch.normalizedSliderPosition
        XCTAssertTrue((0...1).contains(fraction), "Invalid slider position: \(fraction)")
        return fraction * 100
    }
}

#if targetEnvironment(simulator)
/// Prove the device-test path opens its own library, even when the real sample
/// has already been installed. No speech, backup or user account is required.
final class DeviceIsolationUITests: XCTestCase {
    @MainActor func testFreshSampleDoesNotOpenTheUsersShelf() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_DEVICE_ACCEPTANCE"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["Seiun device test"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Welcome to Seiun"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertEqual(app.buttons.matching(identifier: "local-podcast-more").count, 1)
        XCTAssertFalse(app.buttons["local-podcast-read-along"].exists)
        XCTAssertFalse(app.buttons["local-podcast-download"].exists)
        XCTAssertFalse(app.buttons["settings-book-sync"].exists)
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "HOSHI_DEVICE_ACCEPTANCE")
        app.launch()
        XCTAssertTrue(app.hoshiTabButton("Settings").waitForExistence(timeout: 15))
        XCTAssertFalse(app.navigationBars["Seiun device test"].exists)
    }
}
#endif
