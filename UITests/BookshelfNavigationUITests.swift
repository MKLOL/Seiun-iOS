import XCTest

/// Exercise the real shell with the private library tabs and sync enabled, including the iPad mini's
/// shared top row. No toolbar overflow or long menu button should hide routine navigation.
final class BookshelfNavigationUITests: XCTestCase {
    @MainActor func testReportFromMangaCanPreviewAndRemoveAnAppScreenshot() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_ZOOM"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let fixture = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "IDB Zoom Fixture")).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 20))
        fixture.tap()
        let menu = app.buttons["manga-options-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 12))
        menu.tap()
        app.buttons["Report a Bug"].firstMatch.tap()
        let capture = app.buttons["bug-report-capture"]
        XCTAssertTrue(capture.waitForExistence(timeout: 5))
        let preview = app.buttons["bug-report-preview"]
        XCTAssertFalse(preview.exists)
        let send = app.buttons["bug-report-email"]
        XCTAssertEqual(send.label, "Open email draft")
        capture.tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        #if targetEnvironment(simulator)
        // Form lazily creates actions as they scroll into view on compact phones.
        if !send.exists || !send.isHittable { app.swipeUp() }
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertEqual(send.label, "Share report")
        if !preview.exists || !preview.isHittable { app.swipeDown() }
        #endif
        preview.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        app.buttons["bug-report-remove"].tap()
        XCTAssertFalse(preview.exists)
        XCTAssertEqual(send.label, "Open email draft")
        app.buttons["close-bug-report"].tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
    }

    #if targetEnvironment(simulator)
    @MainActor func testSettingsReportProtectsTextAndDiscard() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        app.waitForHoshiTab("Settings", timeout: 15).tap()
        let report = app.buttons["settings-report-bug"]
        if !report.waitForExistence(timeout: 3) || !report.isHittable { app.swipeUp() }
        report.tap()
        let message = app.descendants(matching: .any)["bug-report-message"].firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        message.tap()
        let contents = "x b 123"
        message.typeText(contents)
        let cancel = app.buttons["close-bug-report"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        // Even a swipe from the leading edge must not pop a dirty Settings form.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.001, dy: 0.4))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.4)))
        XCTAssertTrue(cancel.isHittable)
        cancel.tap()
        let keep = app.alerts.buttons["Keep Editing"]
        XCTAssertTrue(keep.waitForExistence(timeout: 4))
        keep.tap()
        XCTAssertEqual(message.value as? String, contents)
        cancel.tap()
        app.alerts.buttons["Discard"].tap()
        XCTAssertTrue(report.waitForExistence(timeout: 5))
        report.tap()
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertNotEqual(message.value as? String, contents)
    }

    @MainActor func testReportAnotherBugStartsWithoutPreviousScreenshotOrDescription() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_ZOOM"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_OFFLINE_REPORT"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let fixture = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "IDB Zoom Fixture")).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 20))
        fixture.tap()
        let menu = app.buttons["manga-options-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 12))
        menu.tap()
        app.buttons["Report a Bug"].firstMatch.tap()
        let capture = app.buttons["bug-report-capture"]
        let preview = app.buttons["bug-report-preview"]
        let close = app.buttons["close-bug-report"]
        XCTAssertTrue(capture.waitForExistence(timeout: 5))
        capture.tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        close.tap()
        let keep = app.alerts.buttons["Keep Editing"]
        XCTAssertTrue(keep.waitForExistence(timeout: 4), "Even an attachment alone is a draft")
        keep.tap()
        XCTAssertTrue(preview.exists)
        let message = app.descendants(matching: .any)["bug-report-message"].firstMatch
        message.tap()
        message.typeText("first")
        let send = app.buttons["bug-report-send"]
        let copy = app.buttons["bug-report-copy-id"]
        let another = app.buttons["bug-report-another"]
        func submit() {
            if !send.exists || !send.isHittable { app.swipeUp() }
            XCTAssertTrue(send.waitForExistence(timeout: 5))
            XCTAssertTrue(send.isEnabled)
            send.tap()
            let confirm = app.alerts.buttons.matching(NSPredicate(format: "label == %@", "Send")).firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: 4))
            confirm.tap()
            XCTAssertTrue(another.waitForExistence(timeout: 5))
            XCTAssertTrue(copy.exists)
            XCTAssertFalse(send.exists)
        }
        submit()
        copy.tap()
        XCTAssertEqual(copy.label, "Report ID copied")
        another.tap()
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertNotEqual(message.value as? String, "first")
        XCTAssertFalse(preview.exists)
        XCTAssertFalse(app.buttons["bug-report-video-preview"].exists)
        XCTAssertFalse(copy.exists)
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertFalse(send.isEnabled)
        message.tap()
        message.typeText("second")
        submit()
        XCTAssertEqual(copy.label, "Copy report ID")
        XCTAssertEqual(close.label, "Done")
        close.tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
    }
    #endif

    @MainActor func testReportLogsCanBePreviewedAndExcludedBeforeSending() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_OFFLINE_REPORT"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        app.waitForHoshiTab("Settings", timeout: 15).tap()
        let report = app.buttons["settings-report-bug"]
        if !report.waitForExistence(timeout: 3) || !report.isHittable { app.swipeUp() }
        report.tap()
        let logs = app.buttons["bug-report-logs"]
        let preview = app.buttons["bug-report-preview-logs"]
        if !logs.waitForExistence(timeout: 4) || !logs.isHittable { app.swipeUp() }
        XCTAssertTrue(logs.isSelected)
        preview.tap()
        XCTAssertTrue(app.staticTexts["bug-report-log-text"].waitForExistence(timeout: 4))
        app.buttons["bug-report-close-logs"].tap()
        XCTAssertTrue(logs.waitForExistence(timeout: 4))
        logs.tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 3))
        XCTAssertFalse(logs.isSelected)
        let send = app.buttons["bug-report-send"]
        XCTAssertFalse(send.isEnabled)
        logs.tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 3))
        XCTAssertTrue(logs.isSelected)
    }

    @MainActor func testBugReportHasEmailAndCopyOptionsWithoutAnAccount() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        app.waitForHoshiTab("Settings", timeout: 15).tap()
        let report = app.buttons["settings-report-bug"]
        if !report.waitForExistence(timeout: 3) || !report.isHittable { app.swipeUp() }
        XCTAssertTrue(report.waitForExistence(timeout: 5))
        report.tap()
        XCTAssertTrue(app.buttons["bug-report-email"].waitForExistence(timeout: 5))
        let picker = app.descendants(matching: .any)["bug-report-area"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["bug-report-shake-help"].exists)
        XCTAssertTrue(app.buttons["bug-report-pick"].exists)
        XCTAssertTrue(app.buttons["bug-report-video-photos"].exists)
        XCTAssertTrue(app.buttons["bug-report-video-files"].exists)
        picker.tap()
        app.buttons["Books & EPUB"].firstMatch.tap()
        let address = app.buttons["bug-report-copy-address"]
        if !address.isHittable { app.swipeUp() }
        XCTAssertTrue(address.label.contains("ristachedragos@gmail.com"))
        address.tap()
        XCTAssertTrue(address.label.contains("copied"))
        let template = app.buttons["bug-report-copy-template"]
        if !template.isHittable { app.swipeUp() }
        template.tap()
        XCTAssertEqual(template.label, "Report template copied")
        let support = app.descendants(matching: .any)["bug-report-support"].firstMatch
        if !support.exists { app.swipeUp() }
        XCTAssertTrue(support.exists)

        #if targetEnvironment(simulator)
        // Opt in only on a disposable simulator seeded with a test screenshot.
        if ProcessInfo.processInfo.environment["SEIUN_REPORT_TEST_PHOTOS"] == "1" {
            let pick = app.buttons["bug-report-pick"]
            if !pick.isHittable { app.swipeDown() }
            pick.tap()
            let photo = app.images.matching(NSPredicate(format: "label MATCHES %@", "(Photo|Screenshot),.*")).firstMatch
            XCTAssertTrue(photo.waitForExistence(timeout: 8))
            photo.tap()
            XCTAssertTrue(app.buttons["bug-report-preview"].waitForExistence(timeout: 10))
            let share = app.buttons["bug-report-email"]
            if !share.isHittable { app.swipeUp() }
            XCTAssertEqual(share.label, "Share report")
            share.tap()
            let activities = app.otherElements["ActivityListView"]
            XCTAssertTrue(activities.waitForExistence(timeout: 8))
            XCTAssertTrue(activities.staticTexts["Save Image"].waitForExistence(timeout: 5))
            activities.buttons["Close"].tap()
            XCTAssertTrue(activities.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.buttons["bug-report-preview"].exists)
        }
        #endif
    }

    #if targetEnvironment(simulator)
    /// Only opt in on a disposable simulator seeded with a non-personal movie.
    @MainActor func testReportCanPreviewAndRemoveAPhotosVideo() throws {
        guard ProcessInfo.processInfo.environment["SEIUN_REPORT_TEST_VIDEO"] == "1" else {
            throw XCTSkip("This test requires a disposable simulator with a seeded video.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_ZOOM"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        defer { app.terminate() }
        let book = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "IDB Zoom Fixture")).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 20))
        book.tap()
        let menu = app.buttons["manga-options-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 12))
        menu.tap()
        app.buttons["Report a Bug"].firstMatch.tap()
        let capture = app.buttons["bug-report-capture"]
        XCTAssertTrue(capture.waitForExistence(timeout: 5))
        capture.tap()
        let screenshot = app.buttons["bug-report-preview"]
        XCTAssertTrue(screenshot.waitForExistence(timeout: 8))
        let choose = app.buttons["bug-report-video-photos"]
        if !choose.isHittable { app.swipeUp() }
        choose.tap()
        let movie = app.images.matching(NSPredicate(format: "label BEGINSWITH[c] 'Video,'")).firstMatch
        XCTAssertTrue(movie.waitForExistence(timeout: 10))
        movie.tap()
        let preview = app.buttons["bug-report-video-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 40))
        XCTAssertFalse(screenshot.exists)
        XCTAssertEqual(app.buttons["bug-report-email"].label, "Share report")
        if !preview.isHittable { app.swipeDown() }
        preview.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        let remove = app.buttons["bug-report-video-remove"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 4))
        XCTAssertEqual(app.buttons["bug-report-email"].label, "Open email draft")
    }
    #endif

    @MainActor func testCreditsAndBookSyncAccountLinks() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        app.waitForHoshiTab("Settings", timeout: 15).tap()
        let sync = app.buttons["settings-book-sync"]
        XCTAssertTrue(sync.waitForExistence(timeout: 10))
        capture(app, "seiun-settings")
        if !sync.isHittable { app.collectionViews.firstMatch.swipeUp() }
        sync.tap()
        for identifier in ["book-sync-account", "book-sync-delete"] {
            XCTAssertTrue(app.descendants(matching: .any)[identifier].firstMatch.waitForExistence(timeout: 5))
        }
        let instructions = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Delete my account")).firstMatch
        XCTAssertTrue(instructions.waitForExistence(timeout: 5))
        capture(app, "seiun-book-sync")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(sync.waitForExistence(timeout: 5))
        let about = app.buttons["About"]
        // On compact screens the List may only create its final row after a scroll.
        if !about.exists || !about.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(about.waitForExistence(timeout: 5) && about.isHittable)
        about.tap()
        let original = app.staticTexts["credits-hoshi"]
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertTrue(original.label.contains("Manh-Hao Steffen Pham"))
        let samples = app.staticTexts["credits-samples"]
        XCTAssertTrue(samples.waitForExistence(timeout: 5))
        XCTAssertEqual(samples.label, "Thanks to Ioana-Maria Tamas for the drawing in the test video and app. Test video and test manga made by Dragos Ristache. Audio by @voiceover_miho on fiverr.")
        capture(app, "seiun-credits")
    }

    @MainActor func testMangaTextEnlargementPresetsAndLivePreview() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        app.waitForHoshiTab("Settings", timeout: 15).tap()
        let manga = app.buttons["settings-manga"]
        XCTAssertTrue(manga.waitForExistence(timeout: 10))
        manga.tap()
        let enabled = app.switches["manga-text-enlargement-enabled"]
        XCTAssertTrue(enabled.waitForExistence(timeout: 5))
        if enabled.value as? String == "0" { enabled.switches.firstMatch.tap() }
        app.buttons["manga-text-preset-balanced"].tap()
        XCTAssertTrue(app.otherElements["manga-text-preview-12-21"].exists, app.debugDescription)
        let list = app.collectionViews["manga-settings"]
        list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
            .press(forDuration: 0.3, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.64)),
                   withVelocity: .slow, thenHoldForDuration: 0.4)
        capture(app, "ios-small-text-balanced")
        app.buttons["manga-text-preset-strong"].tap()
        XCTAssertTrue(app.otherElements["manga-text-preview-12-33"].exists, app.debugDescription)
        capture(app, "ios-small-text-strong")
        let amount = app.sliders["manga-text-enlargement-amount"]
        amount.adjust(toNormalizedSliderPosition: 0)
        let amountValue = try XCTUnwrap(Int((amount.value as? String ?? "").filter(\.isNumber)))
        XCTAssertLessThan(amountValue, 75)
        let amountResult = 12 + 28 * amountValue / 100
        XCTAssertTrue(app.otherElements["manga-text-preview-12-\(amountResult)"].waitForExistence(timeout: 5))
        app.buttons["manga-text-preset-strong"].tap()
        let threshold = app.sliders["manga-text-enlargement-threshold"]
        threshold.adjust(toNormalizedSliderPosition: 0)
        let thresholdValue = try XCTUnwrap(Int((threshold.value as? String ?? "").filter(\.isNumber)))
        XCTAssertLessThan(thresholdValue, 40)
        let thresholdResult = 12 + max(0, thresholdValue - 12) * 75 / 100
        XCTAssertTrue(app.otherElements["manga-text-preview-12-\(thresholdResult)"].waitForExistence(timeout: 5))
        app.buttons["manga-text-preset-strong"].tap()
        enabled.switches.firstMatch.tap()
        XCTAssertTrue(app.otherElements["manga-text-preview-12-12"].waitForExistence(timeout: 5), app.debugDescription)
        enabled.switches.firstMatch.tap()
        app.terminate()
        app.launch()
        app.waitForHoshiTab("Settings", timeout: 15).tap()
        app.buttons["settings-manga"].tap()
        XCTAssertTrue(app.otherElements["manga-text-preview-12-33"].waitForExistence(timeout: 5), app.debugDescription)
    }

    /// The Dictionary tab was a blank page before a search and after one that found nothing.
    @MainActor func testDictionaryTabSaysWhatItNeedsAndWhenNothingWasFound() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        app.waitForHoshiTab("Dictionary", timeout: 15).tap()
        let empty = app.descendants(matching: .any)["dictionary-search-empty"].firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 10), app.debugDescription)
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.tap()
        field.typeText("zzz\n")
        let nothing = app.staticTexts["No results for “zzz”"]
        XCTAssertTrue(nothing.waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "dictionary-no-results")
        // Offered while no dictionary is installed, as on this fresh simulator.
        let install = app.buttons["dictionary-search-install"]
        if install.exists {
            if !install.isHittable { app.swipeDown() }
            install.tap()
            let done = app.buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 5), app.debugDescription)
            done.tap()
            XCTAssertTrue(nothing.waitForExistence(timeout: 5))
        }
    }

    @MainActor private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        // All five tabs and both import menus are available when signed out.
        if let url = environment["HOSHI_KV_BASE_URL"], let token = environment["HOSHI_KV_TOKEN"] {
            app.launchEnvironment["HOSHI_UI_TESTING_SYNC_URL"] = url
            app.launchEnvironment["HOSHI_UI_TESTING_SYNC_TOKEN"] = token
        } else {
            app.launchEnvironment["HOSHI_UI_TESTING_SYNC_URL"] = "http://localhost"
            app.launchEnvironment["HOSHI_UI_TESTING_SYNC_TOKEN"] = ""
        }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        XCTAssertTrue(app.waitForHoshiTab("Podcasts", timeout: 15).exists, app.debugDescription)
        return app
    }

    #if targetEnvironment(simulator)
    /// Check both kinds of Settings rows (NavigationLink and programmatic push)
    /// with a signed-out library. Target the list so a swipe has a window in visionOS.
    @MainActor private func openRow(_ name: String, title: String, in app: XCUIApplication, scrolls: Int = 3) {
        let row = app.buttons[name].firstMatch
        for _ in 0..<scrolls {
            if row.exists && row.isHittable { break }
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(row.waitForExistence(timeout: 4) && row.isHittable, name)
        row.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 6), title)
        capture(app, "route-" + title)
    }

    @MainActor private func goBack(to title: String, in app: XCUIApplication) {
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Back'")).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5) && back.isHittable, "Back to " + title)
        back.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5), title)
    }

    /// Use the ordinary tab shell, with no sync or external accounts. These are
    /// intentionally multi-step. A fresh app between taps would hide stuck sheets.
    @MainActor private func journeyApp(largeText: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_SYNC_URL"] = "http://localhost"
        app.launchEnvironment["HOSHI_UI_TESTING_SYNC_TOKEN"] = ""
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityLarge"]
        }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        XCTAssertTrue(app.waitForHoshiTab("Settings").exists)
        addTeardownBlock { @MainActor in
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
        }
        return app
    }

    /// XCTest's standard tap can scroll an offscreen control into view.
    /// Touch its actual on-screen center and check the effect at each call site.
    @MainActor private func touch(_ control: XCUIElement, in app: XCUIApplication,
                                  file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(control.waitForExistence(timeout: 6), control.description, file: file, line: line)
        XCTAssertTrue(control.wait(for: \.isHittable, toEqual: true, timeout: 4), control.label, file: file, line: line)
        let rect = control.frame
        XCTAssertTrue(app.frame.contains(CGPoint(x: rect.midX, y: rect.midY)), control.label, file: file, line: line)
        XCTAssertTrue(control.isEnabled, control.label, file: file, line: line)
        control.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    @MainActor private func resumeJourney(_ app: XCUIApplication) {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 6))
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// SwiftUI may expose the entire row as a switch even though only the trailing control responds.
    @MainActor private func tapSettingsSwitch(_ row: XCUIElement) {
        let control = row.switches.firstMatch
        if control.exists {
            control.tap()
        } else {
            row.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                .withOffset(CGVector(dx: -24, dy: 0)).tap()
        }
    }

    @MainActor func testSessionDictionaryCardWidthToggleRestoresCustomSize() {
        let app = journeyApp()
        touch(app.hoshiTabButton("Settings"), in: app)
        openRow("settings-popup-cards", title: "Popup Cards", in: app)
        let full = app.switches["card-dictionary-full-width"].firstMatch
        let slider = app.sliders["card-width"]
        let web = app.webViews.firstMatch
        let form = app.collectionViews["card-controls"].firstMatch
        func reveal(_ element: XCUIElement, down: Bool) {
            for _ in 0..<4 where !element.isHittable {
                if down { form.swipeDown() } else { form.swipeUp() }
            }
            XCTAssertTrue(element.isHittable)
        }
        XCTAssertTrue(full.waitForExistence(timeout: 8))
        XCTAssertTrue(web.waitForExistence(timeout: 5))
        if full.value as? String == "1" { tapSettingsSwitch(full) }
        reveal(slider, down: false)
        slider.adjust(toNormalizedSliderPosition: 0)
        let custom = web.frame.width
        XCTAssertGreaterThanOrEqual(custom, 160)
        XCTAssertLessThan(custom, 205, "The slider must actually replace the 240 pt default")
        reveal(full, down: true)
        tapSettingsSwitch(full)
        XCTAssertEqual(full.value as? String, "1")
        let expected = min(app.frame.width - 12, 600)
        XCTAssertEqual(web.frame.width, expected, accuracy: 1, "A saved custom width cannot override full width")
        touch(app.buttons["card-full-preview"], in: app)
        let bar = app.navigationBars["Card preview"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        XCTAssertEqual(web.frame.width, expected, accuracy: 1)
        touch(bar.buttons["Done"], in: app)
        XCTAssertTrue(bar.waitForNonExistence(timeout: 5))
        tapSettingsSwitch(full)
        XCTAssertEqual(web.frame.width, custom, accuracy: 1, "Disabling full width should restore the user's choice")
        let reset = app.buttons["card-reset"]
        reveal(reset, down: false)
        reset.tap()
        goBack(to: "Settings", in: app)
    }

    @MainActor func testSessionDictionaryClearResetsResultsAndKeepsTyping() {
        let app = journeyApp()
        touch(app.hoshiTabButton("Dictionary"), in: app)
        let field = app.textFields.firstMatch
        let clear = app.buttons["Clear search"]
        let idle = app.staticTexts.matching(NSPredicate(format: "label IN %@",
            ["No dictionary installed", "Your dictionaries are turned off", "Look up a Japanese word"])).firstMatch
        XCTAssertTrue(idle.waitForExistence(timeout: 8), app.debugDescription)
        field.tap()
        field.typeText("zzz\n")
        let first = app.staticTexts["No results for “zzz”"]
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        touch(clear, in: app)
        XCTAssertTrue(first.waitForNonExistence(timeout: 5), "Clearing the search must also remove its old result")
        XCTAssertTrue(idle.waitForExistence(timeout: 5))
        XCTAssertFalse(clear.exists)

        // Clear returns focus. Search a second time without tapping the field.
        field.typeText("zzzzz\n")
        let second = app.staticTexts["No results for “zzzzz”"]
        XCTAssertTrue(second.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("q")
        XCTAssertTrue(second.exists, "Ordinary editing must not submit an unfinished query")
        touch(clear, in: app)
        XCTAssertTrue(idle.waitForExistence(timeout: 5))
        XCTAssertFalse(second.exists)
        XCTAssertFalse(clear.exists)
    }

    @MainActor func testJourneyAppearancePickerTabSwitchAndRelaunch() {
        let app = journeyApp()
        touch(app.hoshiTabButton("Settings"), in: app)
        openRow("App & reading", title: "App & reading", in: app)
        let appearance = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Appearance'")).firstMatch
        func mode(_ name: String) {
            touch(appearance, in: app)
            touch(app.buttons[name].firstMatch, in: app)
            XCTAssertTrue(app.buttons[name].firstMatch.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.navigationBars["App & reading"].exists)
        }
        mode("Sepia")
        let sepia = app.switches["Invert in System Dark Theme"].firstMatch
        XCTAssertTrue(sepia.waitForExistence(timeout: 5))
        touch(app.hoshiTabButton("Books"), in: app)
        touch(app.buttons["bookshelf-options"], in: app)
        touch(app.buttons["Select books"], in: app)
        let done = app.navigationBars.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Delete selected books"].isEnabled)
        touch(done, in: app)
        XCTAssertTrue(app.buttons["bookshelf-options"].waitForExistence(timeout: 5))
        touch(app.hoshiTabButton("Settings"), in: app)
        XCTAssertTrue(sepia.waitForExistence(timeout: 5), "Returning from Books must preserve the settings stack")
        mode("Custom")
        let custom = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Interface'")).firstMatch
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        XCTAssertFalse(sepia.exists)
        resumeJourney(app)
        touch(custom, in: app)
        touch(app.buttons["Dark"].firstMatch, in: app)
        XCTAssertTrue(app.buttons["Dark"].firstMatch.waitForNonExistence(timeout: 5))
        app.terminate()
        app.launch()
        touch(app.waitForHoshiTab("Settings"), in: app)
        openRow("App & reading", title: "App & reading", in: app)
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        XCTAssertTrue([custom.label, custom.value as? String ?? ""].contains { $0.contains("Dark") })
        touch(custom, in: app)
        touch(app.buttons["System"].firstMatch, in: app)
        mode("System")
        XCTAssertTrue(app.switches["Use Sepia as Light Theme"].firstMatch.waitForExistence(timeout: 5))
        goBack(to: "Settings", in: app)
        openRow("Anki", title: "Anki", in: app)
        openRow("AnkiConnect settings", title: "AnkiConnect", in: app)
        goBack(to: "Anki", in: app)
        goBack(to: "Settings", in: app)
        XCTAssertTrue(app.buttons["Dictionaries"].isHittable)
    }

    @MainActor func testJourneyShelfEditorAndSelectionStayReachable() {
        let app = journeyApp()
        let options = app.buttons["bookshelf-options"]
        let shelf = "Travel " + String(UUID().uuidString.prefix(6))
        let name = app.textFields["Shelf name"]
        let bar = app.navigationBars["Manage Shelves"]
        func openEditor() {
            touch(options, in: app)
            touch(app.buttons["Manage shelves"], in: app)
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
        }
        openEditor()
        touch(name, in: app)
        name.typeText("   ")
        XCTAssertFalse(app.buttons["Add Shelf"].isEnabled)
        name.typeText(shelf)
        touch(app.buttons["Add Shelf"], in: app)
        let saved = app.staticTexts[shelf].firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Add Shelf"].isEnabled)
        touch(bar.buttons["Done"], in: app)
        XCTAssertTrue(bar.waitForNonExistence(timeout: 5))
        openEditor()
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        touch(name, in: app)
        name.typeText("  " + shelf + " ")
        XCTAssertTrue((name.value as? String)?.contains(shelf) == true)
        XCTAssertFalse(app.buttons["Add Shelf"].isEnabled, "Duplicate shelf names must not look accepted")
        touch(bar.buttons["Edit"], in: app)
        let done = bar.buttons.matching(NSPredicate(format: "label == 'Done'"))
        XCTAssertTrue(done.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(done.count, 1, "Finish editing and closing the sheet should not have two identical Done buttons")
        touch(done.firstMatch, in: app)
        XCTAssertTrue(bar.buttons["Edit"].waitForExistence(timeout: 5))
        XCTAssertTrue(saved.exists)
        saved.swipeLeft()
        touch(app.buttons["Delete"].firstMatch, in: app)
        XCTAssertTrue(saved.waitForNonExistence(timeout: 4))
        touch(bar.buttons["Done"], in: app)
        XCTAssertTrue(bar.waitForNonExistence(timeout: 5))
        openEditor()
        XCTAssertFalse(saved.exists)
        touch(bar.buttons["Done"], in: app)
        XCTAssertTrue(bar.waitForNonExistence(timeout: 5))
        XCTAssertTrue(options.wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    @MainActor func testJourneyInvalidImportInterruptedThenReopenedWithLargeText() {
        let app = journeyApp(largeText: true)
        let add = app.buttons["bookshelf-add-manga"]
        let field = app.descendants(matching: .any)["manga-url-input"].firstMatch
        let download = app.buttons["manga-url-download"]
        let failure = app.staticTexts["manga-url-error"]
        let cancel = app.navigationBars["Import from URL"].buttons["Cancel"]
        func present() {
            touch(add, in: app)
            touch(app.buttons["bookshelf-manga-url"], in: app)
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            XCTAssertFalse(failure.exists)
            XCTAssertFalse(download.isEnabled)
        }
        present()
        touch(field, in: app)
        field.typeText("bad")
        if !download.isHittable { app.swipeUp() }
        touch(download, in: app)
        XCTAssertTrue(failure.waitForExistence(timeout: 5))
        resumeJourney(app)
        XCTAssertTrue(failure.exists)
        touch(cancel, in: app)
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        present()
        XCTAssertFalse((field.value as? String ?? "").contains("bad"))
        touch(cancel, in: app)
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        touch(app.hoshiTabButton("Settings"), in: app)
        openRow("settings-report-bug", title: "Report a Bug", in: app, scrolls: 6)
        let message = app.descendants(matching: .any)["bug-report-message"].firstMatch
        touch(message, in: app)
        message.typeText("draft 42")
        let close = app.buttons["close-bug-report"]
        touch(close, in: app)
        touch(app.alerts.buttons["Keep Editing"], in: app)
        XCTAssertEqual(message.value as? String, "draft 42")
        touch(close, in: app)
        touch(app.alerts.buttons["Discard"], in: app)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        touch(app.hoshiTabButton("Books"), in: app)
        present()
        touch(cancel, in: app)
        XCTAssertTrue(add.waitForExistence(timeout: 5))
    }

    @MainActor func testSettingsDestinationsRemainReachable() {
        let app = launch()
        app.hoshiTabButton("Settings").tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        capture(app, "route-Settings")
        for (row, title) in [
            ("Dictionaries", "Dictionaries"), ("Anki", "Anki"), ("App & reading", "App & reading"),
            ("settings-manga", "Manga"), ("settings-epub", "EPUB"), ("settings-book-sync", "Private library"),
            ("settings-popup-cards", "Popup Cards"), ("settings-report-bug", "Report a Bug"),
            ("settings-diagnostics", "Diagnostics")
        ] {
            openRow(row, title: title, in: app)
            if row == "settings-epub" {
                openRow("Popup Cards", title: "Popup Cards", in: app, scrolls: 10)
                XCTAssertTrue(app.navigationBars["EPUB"].waitForNonExistence(timeout: 3),
                              "Related settings should replace the EPUB bar, not stack a second one below it.")
                goBack(to: "EPUB", in: app)
            }
            goBack(to: "Settings", in: app)
        }
        openRow("About", title: "About", in: app)
        openRow("Privacy Policy", title: "Privacy", in: app)
        goBack(to: "About", in: app)
        openRow("about-private-access", title: "Private settings", in: app)
        openRow("Translation provider", title: "Translation provider", in: app)
        goBack(to: "Private settings", in: app)
    }

    @MainActor func testEPUBSlidersAnnounceDisplayedValues() throws {
        let app = launch()
        app.hoshiTabButton("Settings").tap()
        openRow("settings-epub", title: "EPUB", in: app)
        let list = app.collectionViews.firstMatch
        func reveal(_ element: XCUIElement) {
            for _ in 0..<10 {
                if element.exists && element.isHittable { return }
                list.swipeUp(velocity: .slow)
            }
            XCTAssertTrue(element.exists && element.isHittable, element.description)
        }
        func check(_ name: String) throws {
            let slider = app.sliders[name].firstMatch
            reveal(slider)
            let value = try XCTUnwrap(slider.value as? String)
            XCTAssertFalse(value.isEmpty)
            let row = list.cells.containing(.slider, identifier: name).firstMatch
            XCTAssertTrue(row.staticTexts[value].firstMatch.exists, "\(name) should display \(value)")
        }
        let mode = list.descendants(matching: .any).matching(
            NSPredicate(format: "label == 'Mode' OR label == 'Paginated' OR label == 'Continuous'")
        ).firstMatch
        reveal(mode)
        let continuous = app.buttons["Continuous"].firstMatch
        let paginated = app.buttons["Paginated"].firstMatch
        let menu = list.buttons["Mode"].firstMatch
        let segmented = continuous.exists && paginated.exists
        let changed = segmented ? !continuous.isSelected : paginated.exists || menu.value as? String == "Paginated"
        if changed {
            if !segmented { (menu.exists ? menu : paginated).tap() }
            continuous.tap()
        }
        try check("Chapter Swipe Distance")
        if changed {
            if !segmented { (menu.exists ? menu : continuous).tap() }
            paginated.tap()
        }
        let advanced = app.switches["Advanced"].firstMatch
        reveal(advanced)
        let expand = advanced.value as? String == "0"
        if expand { tapSettingsSwitch(advanced) }
        XCTAssertEqual(advanced.value as? String, "1")
        for label in ["Line Height", "Character Spacing", "Paragraph Spacing"] {
            try check(label)
        }
        if expand {
            for _ in 0..<6 {
                if advanced.exists && advanced.isHittable { break }
                list.swipeDown(velocity: .slow)
            }
            tapSettingsSwitch(advanced)
            XCTAssertEqual(advanced.value as? String, "0")
        }
    }

    @MainActor func testWideSettingsTitlesStayInTheNavigationBarDuringPush() throws {
        let app = launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.hoshiTabButton("Settings").tap()
        try XCTSkipUnless(app.frame.width >= 840 && min(app.frame.width, app.frame.height) > 600,
                          "Requires a wide iPad window")
        func checkTitle(_ title: String) {
            let navigation = app.navigationBars[title]
            let label = navigation.staticTexts[title].firstMatch
            XCTAssertTrue(label.waitForExistence(timeout: 5))
            XCTAssertEqual(label.frame.midX, app.frame.midX, accuracy: 35, title)
            XCTAssertTrue(navigation.frame.insetBy(dx: -1, dy: -1).contains(label.frame))
        }
        checkTitle("Settings")
        openRow("Advanced", title: "Advanced", in: app)
        checkTitle("Advanced")
        openRow("AnkiConnect", title: "AnkiConnect", in: app)
        checkTitle("AnkiConnect")
        let proof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        proof.name = "wide-settings"
        proof.lifetime = .keepAlways
        add(proof)
        goBack(to: "Advanced", in: app)
        checkTitle("Advanced")
    }

    @MainActor func testAdvancedDestinationsAndShelfManagement() {
        let app = launch()
        app.buttons["bookshelf-options"].tap()
        app.buttons["Manage shelves"].tap()
        XCTAssertTrue(app.navigationBars["Manage Shelves"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["Shelf name"].exists)
        XCTAssertFalse(app.buttons["Add Shelf"].isEnabled)
        capture(app, "route-Shelves")
        app.buttons["Done"].tap()
        app.hoshiTabButton("Settings").tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        openRow("Advanced", title: "Advanced", in: app)
        for (row, title) in [
            ("Audio", "Audio"), ("Statistics", "Statistics"), ("Sasayaki (Audiobooks)", "Sasayaki"),
            ("AnkiConnect", "AnkiConnect"), ("Backup", "Backup"), ("Storage Cleanup", "Storage Cleanup")
        ] {
            openRow(row, title: title, in: app)
            goBack(to: "Advanced", in: app)
        }
    }
    #endif

    @MainActor func testEveryTabAndAddMangaStayDirectlyAccessibleInBothOrientations() {
        let app = launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        let orientations: [UIDeviceOrientation] = app.frame.width > 600 ? [.portrait, .landscapeLeft] : [.portrait]
        for orientation in orientations {
            XCUIDevice.shared.orientation = orientation
            let expectedLandscape = orientation == .landscapeLeft
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (app.frame.width > app.frame.height) == expectedLandscape
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed)
            for title in ["Books", "Dictionary", "Podcasts", "Video", "Settings"] {
                let tab = app.hoshiTabButton(title)
                XCTAssertTrue(tab.isHittable, "\(title) requires overflow: \(app.debugDescription)")
                tab.tap()
                XCTAssertTrue(tab.isSelected, "\(title) did not become the selected tab")
                if title == "Dictionary" {
                    // Dictionary intentionally focuses its search field. Submit the empty
                    // search to dismiss the keyboard before checking tab-bar navigation.
                    let search = app.textFields.firstMatch
                    XCTAssertTrue(search.waitForExistence(timeout: 5))
                    search.typeText("\n")
                }
            }
            app.hoshiTabButton("Settings").tap()
            XCTAssertTrue(app.buttons["settings-manga"].waitForExistence(timeout: 5))
            app.buttons["settings-manga"].tap()
            XCTAssertTrue(app.navigationBars["Manga"].waitForExistence(timeout: 5), app.debugDescription)
            // The Duo cover can expose the system back control outside the
            // navigation bar's accessibility subtree during the push animation.
            let inline = app.navigationBars["Manga"].buttons.firstMatch
            let systemBack = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Back'")).firstMatch
            let back = inline.waitForExistence(timeout: 2) ? inline : systemBack
            XCTAssertTrue(back.waitForExistence(timeout: 5) && back.isHittable, app.debugDescription)
            back.tap()
            XCTAssertTrue(app.buttons["settings-manga"].waitForExistence(timeout: 5), app.debugDescription)
            app.hoshiTabButton("Books").tap()
            let add = app.buttons["bookshelf-add-manga"]
            XCTAssertTrue(add.isHittable, "Add manga must be on the toolbar: \(app.debugDescription)")
            XCTAssertLessThanOrEqual(add.frame.width, 60, "Add manga is an icon button")
            XCTAssertLessThanOrEqual(add.frame.height, 60)
            capture(app, expectedLandscape ? "bookshelf-landscape" : "bookshelf-portrait")
            add.tap()
            app.buttons["bookshelf-manga-files"].tap()
            let cancel = app.buttons["Cancel"].firstMatch
            XCTAssertTrue(cancel.waitForExistence(timeout: 10), app.debugDescription)
            cancel.tap()
        }
    }

    @MainActor func testAddMangaOpensFilesAndEPUBRemainsInBookshelfOptions() {
        let app = launch()
        app.buttons["bookshelf-add-manga"].tap()
        app.buttons["bookshelf-manga-files"].tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "manga-file-picker")
        cancel.tap()
        app.buttons["bookshelf-options"].tap()
        XCTAssertTrue(app.buttons["Select books"].exists)
        XCTAssertTrue(app.buttons["Manage shelves"].exists)
        let epub = app.buttons["Import EPUB"]
        XCTAssertTrue(epub.isHittable, app.debugDescription)
        capture(app, "bookshelf-options")
        epub.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "epub-file-picker")
        cancel.tap()
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}

extension BookshelfNavigationUITests {
    @MainActor func testPodcastsTabOffersTheReadersOwnRecordingsWithoutALibraryAccount() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_SYNC_URL"] = "http://localhost"
        app.launchEnvironment["HOSHI_UI_TESTING_SYNC_TOKEN"] = ""
        app.launch()
        let podcasts = app.waitForHoshiTab("Podcasts", timeout: 15)
        XCTAssertTrue(podcasts.exists, app.debugDescription)
        podcasts.tap()
        XCTAssertTrue(app.navigationBars["Japanese Podcasts"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["local-podcast-add"].exists)
        XCTAssertFalse(app.segmentedControls["podcast-source"].exists, "Lessons belong to a library account.")
        let statistics = app.buttons["podcast-library-statistics"].firstMatch
        XCTAssertTrue(statistics.waitForExistence(timeout: 5))
        statistics.tap()
        XCTAssertTrue(app.navigationBars["Podcast statistics"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls.buttons["Overview"].firstMatch.isSelected)
        app.buttons["podcast-statistics-done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Japanese Podcasts"].waitForExistence(timeout: 5))
        let welcome = app.staticTexts["Welcome to Seiun"].firstMatch
        if ProcessInfo.processInfo.environment["HOSHI_TEST_BUNDLED_MEDIA"] == "1" {
            XCTAssertTrue(welcome.waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertEqual(app.buttons.matching(identifier: "local-podcast-play").count, 1)
            XCTAssertFalse(app.alerts.firstMatch.exists)
            XCTAssertFalse(app.buttons["podcast-play-pause"].exists)
            let transcribe = app.buttons["local-podcast-transcribe"]
            XCTAssertFalse(app.buttons["local-podcast-read-along"].exists)
            if #available(iOS 26, *) { XCTAssertTrue(transcribe.waitForExistence(timeout: 5)) }
            capture(app, "welcome-recording")
            let play = app.buttons["local-podcast-play"]
            play.tap()
            if #available(iOS 26, *) {
                let prompt = app.alerts["Transcribe this recording?"]
                XCTAssertTrue(prompt.waitForExistence(timeout: 5), app.debugDescription)
                XCTAssertTrue(prompt.buttons["Transcribe"].exists)
                XCTAssertFalse(app.buttons["podcast-play-pause"].exists)
                capture(app, "welcome-transcription-offer")
                prompt.buttons["Not now"].tap()
                XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))
                XCTAssertTrue(transcribe.exists, "Declining must leave manual transcription available.")
            }
            let pause = app.buttons["podcast-play-pause"]
            XCTAssertTrue(pause.waitForExistence(timeout: 10))
            XCTAssertEqual(pause.label, "Pause")
            capture(app, "welcome-recording-playing")
            pause.tap()
            play.tap()
            XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 1), "A resume should not prompt again.")
            XCTAssertEqual(pause.label, "Pause")
            XCTAssertFalse(app.buttons["local-podcast-read-along"].exists)
            pause.tap()
            let menu = app.descendants(matching: .any)["local-podcast-more"].firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 5), app.debugDescription)
            menu.tap()
            let delete = app.descendants(matching: .any)["Delete"].firstMatch
            XCTAssertTrue(delete.waitForExistence(timeout: 5), app.debugDescription)
            delete.tap()
            let confirm = app.buttons["Delete"].firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
            confirm.tap()
            XCTAssertTrue(welcome.waitForNonExistence(timeout: 10))
            app.terminate()
            app.launch()
            app.waitForHoshiTab("Podcasts").tap()
            XCTAssertFalse(welcome.waitForExistence(timeout: 2))
        } else if welcome.waitForExistence(timeout: 2) { return }
        XCTAssertTrue(app.buttons["local-podcast-add-empty"].waitForExistence(timeout: 5), "An empty list says how to add a recording.")
        capture(app, "japanese-podcasts-empty")
    }

    @MainActor func testSharedMangaWaitsForWelcomeAndSampleBeforeAskingForRecognition() throws {
        continueAfterFailure = false
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).cbz")
        // A ZIP containing a single one-pixel PNG and no text layer.
        let archive = try XCTUnwrap(Data(base64Encoded: "UEsDBBQAAAAAAAAAIQBf5SOoRAAAAEQAAAAIAAAAcGFnZS5wbmeJUE5HDQoaCgAAAA1JSERSAAAAAQAAAAEIBAAAALUcDAIAAAALSURBVHjaY/z/HwADAwIA75reKgAAAABJRU5ErkJgglBLAQIUAxQAAAAAAAAAIQBf5SOoRAAAAEQAAAAIAAAAAAAAAAAAAACAAQAAAABwYWdlLnBuZ1BLBQYAAAAAAQABADYAAABqAAAAAAA="))
        try archive.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING_TUTORIAL"] = "1"
        app.launchArguments = ["-suiManga.tutorial.completed", "NO", "-firstLaunchSetup.hasLaunched", "NO"]
        app.launch()
        let next = app.buttons["dictionary-setup-continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 20), app.debugDescription)
        app.open(source)
        let recognition = app.alerts["Recognize Japanese text?"]
        XCTAssertFalse(recognition.waitForExistence(timeout: 1))
        if !next.isHittable { app.swipeUp() }
        next.tap()
        let read = app.buttons["read-tutorial-manga"]
        XCTAssertTrue(read.waitForExistence(timeout: 10))
        if !read.isHittable { app.swipeUp() }
        read.tap()
        let back = app.buttons["manga-back"]
        XCTAssertTrue(back.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertFalse(recognition.exists)
        back.tap()
        XCTAssertTrue(recognition.waitForExistence(timeout: 15), app.debugDescription)
        recognition.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["bookshelf-add-manga"].waitForExistence(timeout: 10))
    }

    /// Run on a clean simulator with TEST_RUNNER_HOSHI_TEST_FRESH_LIBRARY=1.
    /// This checks the bundled media without ever starting playback.
    @MainActor func testAutomaticWelcomeLibrariesAndMangaDeletion() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HOSHI_TEST_FRESH_LIBRARY"] == "1")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING_TUTORIAL"] = "1"
        app.launchArguments = ["-suiManga.tutorial.completed", "NO", "-firstLaunchSetup.hasLaunched", "NO",
                               "-audioEnableAutoplay", "NO"]
        app.launch()
        let dictionaries = app.buttons["dictionary-setup-continue"]
        XCTAssertTrue(dictionaries.waitForExistence(timeout: 20))
        if !dictionaries.isHittable { app.swipeUp() }
        dictionaries.tap()
        let skip = app.buttons["Go to my library"]
        XCTAssertTrue(skip.waitForExistence(timeout: 10))
        if !skip.isHittable { app.swipeUp() }
        skip.tap()

        let books = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'manga-book-' AND label CONTAINS 'Seiun Welcome'"))
        let cover = books.firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 10))
        XCTAssertEqual(books.count, 1)
        XCTAssertFalse(app.buttons["manga-back"].exists)
        capture(app, "automatic-books")
        app.waitForHoshiTab("Podcasts").tap()
        XCTAssertTrue(app.staticTexts["Welcome to Seiun"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["podcast-play-pause"].exists)
        capture(app, "automatic-podcasts")
        app.waitForHoshiTab("Video").tap()
        let movie = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'video-row-' AND label CONTAINS 'Welcome to Seiun'")).firstMatch
        XCTAssertTrue(movie.waitForExistence(timeout: 10))
        XCTAssertTrue(movie.label.contains("Japanese subtitles"))
        XCTAssertFalse(app.buttons["video-play-pause"].exists)
        capture(app, "automatic-video")
        app.waitForHoshiTab("Books").tap()
        XCTAssertTrue(cover.waitForExistence(timeout: 5))
        cover.tap()
        let greeting = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "こんにちは")).firstMatch
        XCTAssertTrue(greeting.waitForExistence(timeout: 15))
        app.webViews.firstMatch.swipeRight()
        let pageTwo = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "お忘れなく")).firstMatch
        XCTAssertTrue(pageTwo.waitForExistence(timeout: 10))
        let back = app.buttons["manga-back"]
        back.tap()
        XCTAssertTrue(back.waitForNonExistence(timeout: 5))
        app.terminate()
        app.launchArguments = ["-suiManga.tutorial.completed", "YES", "-audioEnableAutoplay", "NO"]
        app.launch()
        XCTAssertTrue(cover.waitForExistence(timeout: 10))
        XCTAssertEqual(books.count, 1)
        cover.tap()
        XCTAssertTrue(pageTwo.waitForExistence(timeout: 10), "Opening the automatic copy should resume.")
        back.tap()
        XCTAssertTrue(back.waitForNonExistence(timeout: 5))
        cover.press(forDuration: 1)
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        XCTAssertTrue(cover.waitForNonExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["No Books"].waitForExistence(timeout: 10))
        XCTAssertFalse(cover.waitForExistence(timeout: 2))
        capture(app, "automatic-deleted")

        // A deliberate replay after deletion should restore a single working
        // copy at page one. Try the second character with no downloaded dictionary.
        app.buttons["bookshelf-add-manga"].tap()
        let replay = app.buttons["Seiun Welcome · 3 pages"]
        XCTAssertTrue(replay.waitForExistence(timeout: 5))
        replay.tap()
        XCTAssertTrue(greeting.waitForExistence(timeout: 15))
        let word = app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "単語をタップ")).firstMatch
        XCTAssertTrue(word.waitForExistence(timeout: 5))
        word.tap()
        let copy = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Copy bubble text")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        word.coordinate(withNormalizedOffset: CGVector(dx: 0.79, dy: 0.22)).tap()
        XCTAssertTrue(app.staticTexts["単語"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["word; vocabulary item"].firstMatch.waitForExistence(timeout: 5))
        capture(app, "automatic-restored-lookup")
        greeting.tap()
        back.tap()
        XCTAssertTrue(cover.waitForExistence(timeout: 10))
        XCTAssertEqual(books.count, 1)
    }

    @MainActor func testBooksOpensThreePageWelcomeWithoutSetup() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-suiManga.tutorial.completed", "YES", "-audioEnableAutoplay", "NO"]
        app.launch()
        let add = app.buttons["bookshelf-add-manga"]
        XCTAssertTrue(add.waitForExistence(timeout: 15))
        let back = app.buttons["manga-back"]
        let greeting = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "こんにちは")).firstMatch
        add.tap()
        let menuSample = app.buttons["Seiun Welcome · 3 pages"]
        XCTAssertTrue(menuSample.waitForExistence(timeout: 5))
        capture(app, "welcome-books-menu")
        menuSample.tap()
        XCTAssertTrue(greeting.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["dictionary-setup-continue"].exists)
        app.webViews.firstMatch.swipeRight()
        let pageTwo = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "お忘れなく")).firstMatch
        XCTAssertTrue(pageTwo.waitForExistence(timeout: 8))
        app.webViews.firstMatch.swipeRight()
        let finale = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "楽しんでね")).firstMatch
        XCTAssertTrue(finale.waitForExistence(timeout: 8))
        capture(app, "welcome-third-page")
        back.tap()
        XCTAssertTrue(back.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["No Books"].exists)
        capture(app, "welcome-books")
    }

    @MainActor func testFirstLaunchOpensRealTutorialAndKeepsPrivateControlsHidden() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING_TUTORIAL"] = "1"
        app.launchArguments = ["-suiManga.tutorial.completed", "NO", "-firstLaunchSetup.hasLaunched", "NO"]
        app.launch()
        let dictionaryStep = app.buttons["dictionary-setup-continue"]
        XCTAssertTrue(dictionaryStep.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(app.navigationBars["Welcome to Seiun"].exists)
        XCTAssertTrue(app.staticTexts["Set up your dictionaries"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["Seiun – Japanese Immersion"].firstMatch.exists)
        capture(app, "seiun-welcome")
        if !dictionaryStep.isHittable { app.swipeUp() }
        dictionaryStep.tap()
        let start = app.buttons["read-tutorial-manga"]
        XCTAssertTrue(start.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
        if !start.isHittable { app.swipeUp() }
        start.tap()
        let back = app.buttons["manga-back"]
        XCTAssertTrue(back.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertFalse(app.buttons["manga-screenshot-button"].exists)
        let greeting = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "こんにちは")).firstMatch
        XCTAssertTrue(greeting.waitForExistence(timeout: 10), app.debugDescription)
        let hint = app.staticTexts["manga-tutorial-swipe-hint"]
        XCTAssertTrue(hint.waitForExistence(timeout: 5))
        capture(app, "sui-manga-tutorial-reader")
        let wordBubble = app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "単語をタップ")).firstMatch
        XCTAssertTrue(wordBubble.waitForExistence(timeout: 5))
        wordBubble.tap()
        let copy = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Copy bubble text")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        // The first character is at the top of the rightmost vertical column.
        wordBubble.coordinate(withNormalizedOffset: CGVector(dx: 0.79, dy: 0.085)).tap()
        XCTAssertTrue(app.staticTexts["単語"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["word; vocabulary item"].firstMatch.waitForExistence(timeout: 5))
        capture(app, "seiun-welcome-lookup")
        greeting.tap()
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        copy.tap()
        app.webViews.firstMatch.swipeRight()
        let translationBubble = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "お忘れなく")).firstMatch
        XCTAssertTrue(translationBubble.waitForExistence(timeout: 10), app.debugDescription)
        let settingsBubble = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "ふりがなを")).firstMatch
        XCTAssertTrue(settingsBubble.waitForExistence(timeout: 5))
        XCTAssertTrue(hint.waitForExistence(timeout: 5))
        settingsBubble.tap()
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        capture(app, "seiun-welcome-furigana")
        translationBubble.tap()
        let translate = app.buttons["Show translation"]
        XCTAssertTrue(translate.waitForExistence(timeout: 5), app.debugDescription)
        capture(app, "seiun-welcome-translation-button")
        translate.tap()
        XCTAssertTrue(app.navigationBars["Pre-translated"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "read along in English")).firstMatch.exists)
        capture(app, "seiun-welcome-translation")
        let done = app.buttons["close-tutorial-translation"]
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        app.webViews.firstMatch.swipeRight()
        let goodbye = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "楽しんでね")).firstMatch
        XCTAssertTrue(goodbye.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(hint.waitForNonExistence(timeout: 5))
        capture(app, "seiun-welcome-finale")
        back.tap()
        XCTAssertTrue(app.buttons["bookshelf-add-manga"].waitForExistence(timeout: 10))
        let tutorial = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'manga-book-' AND label CONTAINS 'Tutorial'")).firstMatch
        // A pre-existing library can put the unshelved sample below the visible rows.
        for _ in 0..<3 {
            if tutorial.exists && tutorial.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(tutorial.waitForExistence(timeout: 10) && tutorial.isHittable)
        capture(app, "tutorial-cover")
        XCTAssertTrue(app.hoshiTabButton("Podcasts").exists, "The reader's own recordings need no library account.")
        XCTAssertFalse(app.buttons["Sync now"].exists)
    }
}

extension BookshelfNavigationUITests {
    @MainActor func testMangaLinkImportRejectsUntrustedURLBeforeDownloading() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launch()
        let add = app.buttons["bookshelf-add-manga"]
        XCTAssertTrue(add.waitForExistence(timeout: 15), app.debugDescription)
        add.tap()
        let fromURL = app.buttons["bookshelf-manga-url"]
        XCTAssertTrue(fromURL.waitForExistence(timeout: 5), app.debugDescription)
        fromURL.tap()
        let field = app.descendants(matching: .any)["manga-url-input"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.tap()
        field.typeText("http://library.example/example.cbz")
        app.buttons["manga-url-download"].tap()
        let error = app.staticTexts["manga-url-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(error.label.hasPrefix("Paste an https link"), "The link is refused, not tried: " + error.label)
        capture(app, "manga-url-validation")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 5))
    }
}

#if targetEnvironment(simulator)
final class ExternalWebsiteUITests: XCTestCase {
    /// Opt in on a disposable simulator. This opens an external page without signing in.
    @MainActor func testBookSyncOpensTheAccountWebsite() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HOSHI_TEST_EXTERNAL_LINKS"] == "1")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launch()
        app.waitForHoshiTab("Settings", timeout: 15).tap()
        let sync = app.buttons["settings-book-sync"]
        XCTAssertTrue(sync.waitForExistence(timeout: 10))
        if !sync.isHittable { app.collectionViews.firstMatch.swipeUp() }
        sync.tap()
        let manage = app.descendants(matching: .any)["book-sync-delete"].firstMatch
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        manage.tap()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 10))
        app.activate()
    }
}
#endif
