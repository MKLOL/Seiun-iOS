import XCTest
import UIKit

final class VideoPlayerUITests: XCTestCase {
    #if targetEnvironment(simulator)
    /// The simulator mounts the real Saved study view. Only the
    /// library, dictionary and subtitle metadata are fixtures. No Anki request.
    @MainActor func testSavedStudyBothEntrancesWordReviewAndFilteredSelection() {
        continueAfterFailure = false
        let app = XCUIApplication()
        for key in ["HOSHI_UI_TESTING", "HOSHI_UI_TESTING_VIDEO", "HOSHI_UI_TESTING_SAVED_STUDY"] {
            app.launchEnvironment[key] = "1"
        }
        app.launch()
        let saved = app.buttons["study-saved"]
        func openSaved(_ count: Int) {
            XCTAssertTrue(wait(15) { saved.exists && saved.isHittable && saved.value as? String == "\(count) saved" })
            saved.tap()
            XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        }

        openSaved(2)
        XCTAssertTrue(app.buttons["Anki (1)"].exists)
        app.buttons["Done"].tap()
        #if SEIUN_MAC_BUILD
        app.buttons["Show study window"].tap()
        XCTAssertTrue(app.staticTexts["Waiting for a video"].waitForExistence(timeout: 5))
        openSaved(2)
        #else
        openSaved(2)
        app.buttons["Lessons (1)"].tap()
        #endif
        let cat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "猫")).firstMatch
        XCTAssertTrue(cat.waitForExistence(timeout: 5))
        cat.tap()
        let japanese = app.descendants(matching: .any)["translation-japanese"].firstMatch
        let cancel = app.buttons["study-word-cancel"].firstMatch
        let confirm = app.buttons["study-word-confirm"].firstMatch
        let table = app.buttons["study-table-word-1"].firstMatch
        func checkCard() {
            XCTAssertTrue(confirm.waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["study-word-meaning"].firstMatch.label.contains("Fixture cat definition"))
            XCTAssertEqual(app.staticTexts["study-word-expression"].firstMatch.label, "猫")
        }
        XCTAssertTrue(wait { japanese.exists && japanese.isHittable })
        japanese.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.65))
            .withOffset(CGVector(dx: 10, dy: 0)).tap()
        checkCard()
        cancel.tap()
        XCTAssertTrue(wait { !cancel.exists && table.isHittable })
        let unmatched = app.buttons["study-table-word-2"].firstMatch
        unmatched.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        XCTAssertFalse(confirm.exists)
        XCTAssertEqual(app.staticTexts["study-word-meaning"].firstMatch.label, "Bird")
        cancel.tap()
        for save in [false, true] {
            XCTAssertTrue(wait { !cancel.exists && table.isHittable })
            table.tap()
            checkCard()
            (save ? confirm : cancel).tap()
        }
        XCTAssertTrue(wait { !cancel.exists && table.isHittable })
        table.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        XCTAssertFalse(confirm.exists)
        XCTAssertTrue(app.staticTexts["study-word-meaning"].firstMatch.label.contains("Fixture cat definition"))
        cancel.tap()
        XCTAssertTrue(wait { !cancel.exists })
        // The library behind this sheet also has a navigation bar on iPad.
        let back = app.navigationBars["0:01"].buttons.firstMatch
        XCTAssertTrue(wait { back.exists && back.isHittable })
        back.tap()
        let words = app.buttons["Anki (2)"]
        XCTAssertTrue(words.waitForExistence(timeout: 5))
        words.tap()
        let checks = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "study-export-check-"))
        XCTAssertTrue(wait { checks.count == 2 })
        checks.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["1 of 2 selected"].waitForExistence(timeout: 5))
        app.buttons["study-select-all"].tap()
        XCTAssertTrue(app.staticTexts["2 of 2 selected"].waitForExistence(timeout: 5))
        let search = app.searchFields["Video, subtitle, translation or word"].firstMatch
        XCTAssertTrue(wait { search.exists && search.isHittable }, app.debugDescription)
        search.tap()
        search.typeText("Kitten")
        XCTAssertTrue(app.staticTexts["1 of 1 selected"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["study-excluded-checks"].exists)
        XCTAssertEqual(checks.count, 1)
        XCTAssertTrue(checks.firstMatch.label.contains("猫"))
        app.buttons["study-select-all"].tap()
        XCTAssertTrue(app.staticTexts["0 of 1 selected"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["study-excluded-checks"].exists)
    }

    @MainActor func testSkipIntroIsOptionalAndKeepsPausedAndPlayingIntent() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_TRANSLATIONS"] = "intro"
        if let path = ProcessInfo.processInfo.environment["SEIUN_INTRO_MOVIE"] {
            app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_HISTORY_FILE"] = path
        }
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        app.launch()
        let skip = app.buttons["video-skip-intro"]
        let play = app.buttons["video-play-pause"]
        let clock = app.staticTexts["video-time"]
        let expand = app.buttons["video-toggle-controls"]
        XCTAssertTrue(skip.waitForExistence(timeout: 60))
        XCTAssertTrue(wait { skip.isHittable && play.label == "Pause" })
        app.buttons["video-tap-toggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4)).tap()
        XCTAssertTrue(wait { play.label == "Play" && skip.isHittable })
        XCTAssertTrue(app.frame.contains(skip.frame))
        XCTAssertGreaterThanOrEqual(skip.frame.height, 44)
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait { app.frame.width > app.frame.height && expand.isHittable })
        if expand.label == "Expand video" { expand.tap() }
        XCTAssertTrue(wait { expand.label == "Show controls" && skip.isHittable })
        XCTAssertGreaterThan(skip.frame.midX, app.frame.midX)
        XCTAssertGreaterThan(skip.frame.midY, app.frame.midY)
        let before = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        before.name = "opening-offer"
        before.lifetime = .keepAlways
        add(before)
        skip.tap()
        XCTAssertTrue(skip.waitForNonExistence(timeout: 5))
        XCTAssertTrue(wait { expand.exists && expand.label == "Show controls" })
        let after = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        after.name = "opening-finished"
        after.lifetime = .keepAlways
        add(after)
        expand.tap()
        XCTAssertTrue(wait { clock.exists && clock.label == "1:31" && play.label == "Play" })
        // Rewind to the closing marker. Holding the last subtitle must not
        // suppress the offer on re-entry or keep it alive after the skip.
        app.typeKey(XCUIKeyboardKey.upArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(wait { skip.isHittable && clock.label == "1:25" })
        let markerFrame = skip.frame
        play.tap()
        XCTAssertTrue(wait { play.label == "Pause" && skip.isHittable })
        XCTAssertEqual(skip.frame.midY, markerFrame.midY, accuracy: 1)
        skip.tap()
        XCTAssertTrue(skip.waitForNonExistence(timeout: 5))
        XCTAssertTrue(wait { play.label == "Pause" && ["1:32", "1:33", "1:34"].contains(clock.label) })
    }

    /// Use a 16-second or longer local movie when provided, with synthetic aligned
    /// subtitles. Select a known line while paused so startup speed cannot affect history.
    @MainActor private func launchPausedHistoryFixture(anki: Bool = false, waitForListeningTime: Bool = false,
                                                       liveStudy: Bool = false, resetDictionary: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_TRANSLATIONS"] = liveStudy ? "liveStudy" : "history"
        if resetDictionary {
            app.launchArguments += ["-popupFullWidth", "<false/>", "-dictionaryCardStyle", "none",
                                    "-popupWidth", "240", "-popupHeight", "170"]
        }
        if anki { app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_ANKI"] = "1" }
        if let path = ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"] {
            app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_HISTORY_FILE"] = path
        }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let play = app.buttons["video-play-pause"]
        XCTAssertTrue(play.waitForExistence(timeout: 60))
        let surface = app.otherElements["video-surface"]
        XCTAssertTrue(wait(15) { (surface.value as? String)?.hasPrefix("Video rendered") == true && play.label == "Pause" })
        if waitForListeningTime {
            let clock = app.staticTexts["video-time"]
            XCTAssertTrue(wait(8) { clock.exists && !["0:00", "0:01"].contains(clock.label) && play.label == "Pause" })
        }
        // iPadOS may temporarily cover the transport with its window banner.
        app.buttons["video-tap-toggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4)).tap()
        XCTAssertTrue(wait { play.label == "Play" })
        app.buttons["video-subtitle-list"].tap()
        let line = liveStudy ? "猫がいる。" : "出発の時間だ。"
        let cue = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", line)).firstMatch
        XCTAssertTrue(cue.waitForExistence(timeout: 5))
        cue.tap()
        let reveal = app.buttons["video-translation"]
        XCTAssertTrue(wait(10) { reveal.exists && reveal.isHittable &&
            app.staticTexts["video-time"].label == "0:08" && play.label == "Play" })
        let video = app.buttons["video-tap-toggle"]
        let subtitle = app.webViews["current-subtitle"]
        XCTAssertTrue(wait {
            let space = video.frame.maxY - subtitle.frame.maxY
            return space >= -1 && space <= 10 && subtitle.frame.width >= video.frame.width - 74
        }, "One line uses the bottom of the letterbox and all horizontal space except the button and margins")
        return app
    }

    @MainActor private func assertPlayingEarlierSubtitle(_ app: XCUIApplication) {
        let play = app.buttons["video-play-pause"]
        let clock = app.staticTexts["video-time"]
        XCTAssertTrue(wait(10) {
            !app.buttons["video-translation-done"].exists && play.exists && play.label == "Pause"
                && ["0:03", "0:04", "0:05", "0:06"].contains(clock.label)
        }, "Play from here must start the selected line, even after a manual pause")
        let first = clock.label
        XCTAssertTrue(wait { clock.label != first && play.label == "Pause" })
        play.tap()
    }

    #if !SEIUN_MAC_BUILD
    /// Queue from the actual player, without a preseeded bookmark or an external Anki request.
    @MainActor func testLiveTranslationQueuesWordAndReturnsToSamePausedMovie() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"]?.isEmpty == false,
                          "Supply a local movie with audio and at least 16 seconds of footage.")
        let app = launchPausedHistoryFixture(anki: true, liveStudy: true)
        let surface = app.otherElements["video-surface"]
        let session = try XCTUnwrap(output(for: surface)).session
        let clock = app.staticTexts["video-time"]
        let position = clock.label
        app.buttons["video-translation"].tap()

        let japanese = app.descendants(matching: .any)["translation-japanese"].firstMatch
        XCTAssertTrue(wait { japanese.exists && japanese.isHittable && japanese.label.contains("猫") })
        japanese.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.65))
            .withOffset(CGVector(dx: 10, dy: 0)).tap()
        let confirm = app.buttons["study-word-confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["study-word-expression"].firstMatch.label, "猫")
        XCTAssertTrue(app.staticTexts["study-word-meaning"].firstMatch.label.contains("Fixture cat definition"))
        confirm.tap()

        let saved = app.buttons["study-saved"].firstMatch
        XCTAssertTrue(wait { !confirm.exists && saved.exists && saved.isHittable && saved.value as? String == "1 saved" })
        saved.tap()
        let check = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "study-export-check-")).firstMatch
        XCTAssertTrue(check.waitForExistence(timeout: 5))
        XCTAssertTrue(check.label.contains("猫"))
        check.tap()
        XCTAssertTrue(app.staticTexts["1 of 1 selected"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["Done"].firstMatch.tap()
        let done = app.buttons["video-translation-done"]
        XCTAssertTrue(wait { !check.exists && done.exists && done.isHittable })
        done.tap()

        let play = app.buttons["video-play-pause"]
        XCTAssertTrue(wait { !done.exists && play.exists && play.label == "Play" && clock.label == position })
        XCTAssertEqual(output(for: surface)?.session, session, "Closing Saved study must keep the paused decoder")
        XCTAssertFalse(app.staticTexts["video-test-anki-switch"].exists)
    }
    #endif

    @MainActor func testTranslationHistoryBrowsesWithoutSeekingAndReplaysEarlierLine() {
        let app = launchPausedHistoryFixture()
        let reveal = app.buttons["video-translation"]
        let done = app.buttons["video-translation-done"]
        let older = app.buttons["translation-previous"]
        let newer = app.buttons["translation-next"]
        let ticket = app.scrollViews["translation-detail"].staticTexts["I have my ticket."]
        let departure = app.scrollViews["translation-detail"].staticTexts["Time to leave."]
        let availableWidth = app.buttons["video-tap-toggle"].frame.width
        reveal.tap()
        XCTAssertTrue(departure.waitForExistence(timeout: 5))
        XCTAssertFalse(newer.isEnabled)
        let earlier = NSPredicate(format: "label CONTAINS %@", "切符がある。")
        let future = NSPredicate(format: "label CONTAINS %@", "駅に着いた。")
        if availableWidth >= 560 {
            let recent = app.scrollViews["recent-subtitles"]
            let detail = app.scrollViews["translation-detail"]
            XCTAssertTrue(recent.waitForExistence(timeout: 5))
            XCTAssertTrue(detail.exists)
            XCTAssertLessThanOrEqual(recent.frame.maxX, detail.frame.minX + 1)
            XCTAssertGreaterThanOrEqual(detail.frame.maxX - recent.frame.minX, min(950, availableWidth - 100))
            XCTAssertEqual(recent.buttons.count, 3)
            XCTAssertFalse(recent.buttons.matching(future).firstMatch.exists)
            let row = recent.buttons.matching(earlier).firstMatch
            #if !SEIUN_MAC_BUILD
            XCTAssertEqual(row.value as? String, "I have my ticket.")
            XCTAssertTrue(recent.buttons.allElementsBoundByIndex.contains {
                ($0.value as? String) == "The train is here."
            }, "A saved study lesson should preview only the translation in its row")
            #endif
            row.tap()
        } else {
            app.buttons["recent-subtitles-menu"].tap()
            let row = app.buttons.matching(earlier).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons.matching(future).firstMatch.exists)
            row.tap()
        }
        XCTAssertTrue(ticket.waitForExistence(timeout: 5))
        XCTAssertTrue(departure.waitForNonExistence(timeout: 3))
        older.tap()
        let translation = app.scrollViews["translation-detail"].staticTexts["The train is here."]
        XCTAssertTrue(translation.waitForExistence(timeout: 5))
        let meaning = app.staticTexts["Meaning"]
        let note = app.staticTexts["が marks the subject."]
        XCTAssertTrue(meaning.waitForExistence(timeout: 5))
        XCTAssertTrue(note.exists)
        XCTAssertGreaterThan(translation.frame.minY, done.frame.maxY)
        XCTAssertGreaterThan(meaning.frame.minY, translation.frame.maxY)
        XCTAssertLessThanOrEqual(meaning.frame.maxX, app.scrollViews["translation-detail"].frame.maxX)
        XCTAssertGreaterThan(note.frame.minY, app.staticTexts["kita"].frame.maxY)
        XCTAssertFalse(older.isEnabled)
        let backToPause = app.buttons["translation-return-to-pause"]
        for button in [backToPause, done] {
            XCTAssertTrue(button.isHittable)
            let frame = button.frame
            XCTAssertGreaterThanOrEqual(frame.width, 44, "\(button.identifier) \(frame)")
            XCTAssertGreaterThanOrEqual(frame.height, 44, "\(button.identifier) \(frame)")
        }
        backToPause.tap()
        XCTAssertTrue(departure.waitForExistence(timeout: 5))
        XCTAssertFalse(newer.isEnabled)
        XCTAssertFalse(backToPause.exists)
        older.tap()
        XCTAssertTrue(ticket.waitForExistence(timeout: 5))
        older.tap()
        XCTAssertTrue(translation.waitForExistence(timeout: 5))
        newer.tap()
        XCTAssertTrue(ticket.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5), "Done must dismiss the card. \(app.debugDescription)")
        XCTAssertTrue(wait { reveal.exists && reveal.isHittable && app.buttons["video-play-pause"].label == "Play" },
                      "The translation must be immediately reachable after closing history. \(app.debugDescription)")
        XCTAssertEqual(app.staticTexts["video-time"].label, "0:08", "Browsing must leave the clock where the panel opened")
        let restored = reveal.frame
        XCTAssertTrue(restored.width >= 44 && restored.height >= 44 && app.frame.contains(restored))
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: restored.midX, dy: restored.midY)).tap()
        XCTAssertTrue(departure.waitForExistence(timeout: 5))
        older.tap()
        XCTAssertTrue(ticket.waitForExistence(timeout: 5))
        app.buttons["play-translation-subtitle"].tap()
        assertPlayingEarlierSubtitle(app)
    }

    @MainActor func testFullscreenControlsStayAtScreenEdgesWhileStudying() {
        let app = launchPausedHistoryFixture()
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let restore = app.buttons["video-toggle-controls"]
        let strip = app.descendants(matching: .any)["video-bottom-progress"].firstMatch
        let tablet = app.frame.width >= 600
        func checkEdges(_ step: String) {
            XCTAssertTrue(wait {
                strip.exists && abs(strip.frame.maxY - app.frame.maxY) <= 2 &&
                    abs(strip.frame.height - 2) <= 1 && strip.frame.width >= app.frame.width * 0.80
            }, "\(step) progress should stay at the bottom of \(app.frame), got \(strip.exists ? strip.frame : .zero)")
            if tablet {
                let left = strip.frame.minX - app.frame.minX
                let right = app.frame.maxX - strip.frame.maxX
                XCTAssertGreaterThanOrEqual(left, 24, "Timeline start must clear the rounded display")
                XCTAssertEqual(left, right, accuracy: 1, "The track and both endpoints must be centered")
            }
            XCTAssertTrue(wait { restore.exists && restore.label == "Show controls" && app.frame.contains(restore.frame) })
            XCTAssertGreaterThanOrEqual(restore.frame.height, 44)
            if tablet {
                XCTAssertLessThanOrEqual(restore.frame.minY - app.frame.minY, 18,
                                         "The upper-right control must stay near the corner")
            }
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait { app.frame.width > app.frame.height && restore.isHittable })
        if restore.label == "Expand video" { restore.tap() }
        XCTAssertTrue(wait { restore.label == "Show controls" })
        checkEdges("Landscape")
        for _ in 0..<2 {
            app.buttons["video-translation"].tap()
            let done = app.buttons["video-translation-done"]
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            app.buttons["translation-previous"].tap()
            done.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 4))
            checkEdges("After translation")
            // XCTest can cache a hidden accessibility state after modal dismissal.
            // Verify that the center of the visible control still takes a tap.
            let location = restore.frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: location.midX, dy: location.midY)).tap()
            XCTAssertTrue(wait { app.buttons["video-play-pause"].exists && restore.label == "Expand video" })
            restore.tap()
            XCTAssertTrue(wait { restore.label == "Show controls" })
        }
        if tablet {
            XCUIDevice.shared.orientation = .portrait
            XCTAssertTrue(wait { app.frame.height > app.frame.width && restore.isHittable })
            checkEdges("Portrait")
        }
        restore.tap()
        XCTAssertTrue(app.buttons["video-play-pause"].waitForExistence(timeout: 5))
        XCTAssertTrue(strip.waitForNonExistence(timeout: 4))
    }

    @MainActor func testTranslationClosesAtTheOriginalTapWithoutSeeking() {
        let app = launchPausedHistoryFixture()
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let toggle = app.buttons["video-translation"]
        let done = app.buttons["video-translation-done"]
        let close = app.buttons["video-translation-close-in-place"]
        let controls = app.buttons["video-toggle-controls"]
        let card = app.descendants(matching: .any)["video-translation-card"].firstMatch
        let line = app.webViews["current-subtitle"]
        // The same physical tap must work even if browsing history changes panel content.
        for expanded in [false, true] {
            if expanded {
                XCUIDevice.shared.orientation = .landscapeLeft
                XCTAssertTrue(wait { app.frame.width > app.frame.height && controls.isHittable })
                if controls.label == "Expand video" { controls.tap() }
                XCTAssertTrue(wait { controls.label == "Show controls" })
            }
            XCTAssertTrue(wait { toggle.isHittable && abs(toggle.frame.maxY - line.frame.maxY - 4) < 2 },
                          "Expected bottom alignment, got \(toggle.frame) beside \(line.frame)")
            let original = toggle.frame
            let finger = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: original.midX, dy: original.midY))
            finger.tap()
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            XCTAssertTrue(close.isHittable)
            XCTAssertEqual(close.frame.midX, original.midX, accuracy: 1)
            XCTAssertEqual(close.frame.midY, original.midY, accuracy: 1)
            XCTAssertTrue(card.exists)
            XCTAssertFalse(card.frame.intersects(original), "The card covers Translate at \(original), card \(card.frame)")
            let height = card.frame.height
            if min(app.frame.width, app.frame.height) >= 600 {
                XCTAssertGreaterThan(height, app.frame.height * 0.6, "Study panel shrank away from the caption")
            }
            app.buttons["translation-previous"].tap()
            XCTAssertTrue(app.scrollViews["translation-detail"].staticTexts["I have my ticket."].waitForExistence(timeout: 5))
            XCTAssertEqual(card.frame.height, height, accuracy: 1, "Changing subtitles moved the panel")
            finger.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 4))
            XCTAssertTrue(wait { toggle.isHittable && toggle.frame == original })
        }
        controls.tap()
        XCTAssertTrue(wait { app.buttons["video-play-pause"].label == "Play" && app.staticTexts["video-time"].label == "0:08" })
    }

    @MainActor func testTranslationSecondTapResumesMovingVideoInSameSession() throws {
        let app = launchPausedHistoryFixture()
        let play = app.buttons["video-play-pause"]
        let surface = app.otherElements["video-surface"]
        let before = try XCTUnwrap(output(for: surface))
        play.tap()
        XCTAssertTrue(wait { play.label == "Pause" })
        let target = app.buttons["video-translation"].frame
        let finger = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: target.midX, dy: target.midY))
        finger.tap()
        let close = app.buttons["video-translation-close-in-place"]
        XCTAssertTrue(close.waitForExistence(timeout: 4))
        XCTAssertTrue(close.frame.contains(CGPoint(x: target.midX, y: target.midY)))
        finger.tap()
        XCTAssertTrue(wait { !close.exists && play.label == "Pause" })
        let resumed = try XCTUnwrap(output(for: surface))
        XCTAssertEqual(resumed.session, before.session)
        XCTAssertTrue(wait(5) {
            guard let next = output(for: surface) else { return false }
            return next.session == before.session && next.frames >= resumed.frames + 8
        }, "The same decoder should be displaying new video frames after dismissal")
        play.tap()
    }

    @MainActor func testWrappedSubtitleKeepsLookupClearOnRotation() {
        let app = launchPausedHistoryFixture()
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        app.buttons["video-subtitle-list"].tap()
        let cue = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "駅に着いた。")).firstMatch
        XCTAssertTrue(cue.waitForExistence(timeout: 5))
        cue.tap()
        let line = app.webViews["current-subtitle"]
        let word = line.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "本")).firstMatch
        let translate = app.buttons["video-translation"]
        XCTAssertTrue(word.waitForExistence(timeout: 10))
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(wait {
                line.frame.height > 55 && line.frame.height <= 108 && word.isHittable &&
                    translate.isHittable && abs(translate.frame.maxY - line.frame.maxY - 4) < 2
            }, "Keep this two-line caption compact and tappable after resizing, got \(line.frame)")
        }
        word.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.75)).tap()
        let card = app.webViews.matching(NSPredicate(format: "identifier != %@", "current-subtitle")).firstMatch
        XCTAssertTrue(wait { card.exists && card.frame.maxY <= line.frame.minY && translate.isHittable })
        XCTAssertEqual(app.staticTexts["video-time"].label, "0:12")
    }

    /// Exercise the picture's tap recognizer separately from the play button.
    /// A moving clock alone doesn't mean the video and audio have resumed.
    @MainActor func testPictureTapsAndManualLookupsResumeTheSamePlayer() throws {
        let hinge = XCUIDevice.shared.hinge
        hinge?.angle = 0
        defer { hinge?.angle = 0 }
        let app = launchPausedHistoryFixture()
        let play = app.buttons["video-play-pause"]
        let clock = app.staticTexts["video-time"]
        let surface = app.otherElements["video-surface"]
        let original = surface.frame
        let session = try XCTUnwrap(output(for: surface)?.session)
        let hasAudio = ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"] != nil
        let video = app.buttons["video-tap-toggle"]
        func tapPicture() {
            video.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4)).tap()
        }
        func resumeAndPause(tappingPicture: Bool) throws {
            let paused = try XCTUnwrap(output(for: surface))
            let position = clock.label
            XCTAssertEqual(paused.session, session)
            if tappingPicture { tapPicture() } else { play.tap() }
            XCTAssertTrue(wait(8) {
                guard let now = output(for: surface) else { return false }
                return now.session == session && now.frames >= paused.frames + 8
                    && (!hasAudio || now.buffers >= paused.buffers + 8)
                    && clock.label != position && play.label == "Pause"
            }, "Missing live output after a manual pause at \(position). \(String(describing: surface.value))")
            tapPicture()
            XCTAssertTrue(wait { play.label == "Play" })
            XCTAssertEqual(output(for: surface)?.session, session,
                           "Paused at \(clock.label) after resuming from \(position). \(String(describing: surface.value))")
            assertSamePictureFrame(surface, original, "after toggling playback")
        }

        // No word taps at all, then repeated word taps during a manual pause.
        try resumeAndPause(tappingPicture: true)
        try resumeAndPause(tappingPicture: false)
        app.buttons["video-subtitle-list"].tap()
        let cue = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "駅に着いた。")).firstMatch
        XCTAssertTrue(cue.waitForExistence(timeout: 5))
        cue.tap()
        XCTAssertTrue(wait { clock.label == "0:12" && play.label == "Play" })
        for attempt in 0..<3 {
            let baseline = openClipDictionary(in: app)
            if let hinge, attempt == 2 {
                // Folding away a lookup must preserve the manual pause and
                // the current decoder just like dismissing it with a tap.
                hinge.angle = .pi
                XCTAssertTrue(wait(12) { app.windows.firstMatch.frame.width >= 600 })
                XCTAssertTrue(wait { !app.otherElements["video-dismiss-popup"].exists })
                hinge.angle = 0
                XCTAssertTrue(wait(12) { app.windows.firstMatch.frame.width < 600 && play.isHittable })
            } else {
                app.otherElements["video-dismiss-popup"].tap()
            }
            assertDictionaryClosed(in: app, baseline: baseline, playing: false, "A manual pause must persist")
            XCTAssertEqual(clock.label, "0:12")
            XCTAssertEqual(output(for: surface)?.session, session)
        }
        try resumeAndPause(tappingPicture: true)
    }

    /// Arm the same return path as opening an AnkiMobile draft, then background the
    /// app for real without sending a note to the tester's Anki collection.
    @MainActor func testVideoAnkiReturnKeepsLookupAndPlayer() throws {
        let app = launchPausedHistoryFixture(anki: true)
        app.buttons["video-subtitle-list"].tap()
        let cue = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "駅に着いた。")).firstMatch
        XCTAssertTrue(cue.waitForExistence(timeout: 5))
        cue.tap()
        let clock = app.staticTexts["video-time"]
        let play = app.buttons["video-play-pause"]
        XCTAssertTrue(wait { clock.label == "0:12" && play.label == "Play" })
        let surface = app.otherElements["video-surface"]
        let original = surface.frame
        // The generated grey fixture is silent. A supplied local movie must have audio.
        let realClip = ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"] != nil
        // Restrict the sample to the picture so controls or the next subtitle cannot
        // make a frozen movie look as if it is playing.
        func picture() -> Data? {
            guard let image = surface.screenshot().image.cgImage else { return nil }
            let width = CGFloat(image.width), height = CGFloat(image.height)
            let region = CGRect(x: width / 6, y: height / 4, width: width * 2 / 3, height: height / 3)
            return image.cropping(to: region.integral).flatMap { UIImage(cgImage: $0).pngData() }
        }
        let pausedImage = try XCTUnwrap(picture())
        let baseline = openClipDictionary(in: app, startingWith: "本")
        let before = try XCTUnwrap(output(for: surface))
        let add = app.webViews.buttons["Add to Anki"]
        XCTAssertTrue(wait { add.isHittable && add.isEnabled })
        add.tap()
        XCTAssertTrue(app.staticTexts["video-test-anki-switch"].waitForExistence(timeout: 15))

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(wait {
            let state = app.state
            return state == .runningBackground || state == .runningBackgroundSuspended
        })
        app.activate()
        let dismiss = app.otherElements["video-dismiss-popup"]
        XCTAssertTrue(wait { dismiss.exists && app.webViews.count > baseline && play.label == "Play" })
        XCTAssertTrue(app.webViews.buttons["In Anki"].waitForExistence(timeout: 5))
        XCTAssertEqual(clock.label, "0:12")
        XCTAssertEqual(output(for: surface)?.session, before.session, "Returning must not reopen the movie")
        assertSamePictureFrame(surface, original, "on return from Anki")
        dismiss.tap()
        assertDictionaryClosed(in: app, baseline: baseline, playing: false, "The original pause must survive Anki")
        XCTAssertEqual(clock.label, "0:12")
        let paused = try XCTUnwrap(output(for: surface))
        XCTAssertEqual(paused.session, before.session)

        XCTAssertTrue(wait { picture() == pausedImage }, "Returning should preserve the paused image itself")
        play.tap()
        XCTAssertTrue(wait(10) {
            guard let now = output(for: surface) else { return false }
            return now.session == before.session && now.frames >= paused.frames + 8
                && (!realClip || now.buffers >= paused.buffers + 8)
                && play.label == "Pause" && clock.label != "0:12"
        }, "Play after Anki must resume the same decoder. Before \(paused), now \(String(describing: surface.value))")
        if realClip {
            let resumed = try XCTUnwrap(picture())
            XCTAssertNotEqual(resumed, pausedImage, "Playing after Anki must replace the paused picture")
            XCTAssertTrue(wait { picture().map { $0 != resumed } == true }, "The video froze after Anki")
            assertSamePictureFrame(surface, original, "after resuming from Anki")
        } else {
            assertClipAdvances(surface, in: app, frame: original, "after resuming from Anki")
        }
        XCTAssertEqual(output(for: surface)?.session, before.session)
    }

    @MainActor func testPlayerKeysStepWithoutPlayingAndTranslateInFullscreenOrFromLookup() {
        let app = launchPausedHistoryFixture()
        let play = app.buttons["video-play-pause"]
        let clock = app.staticTexts["video-time"]
        let expand = app.buttons["video-toggle-controls"]
        let detail = app.scrollViews["translation-detail"]
        app.typeKey(XCUIKeyboardKey.upArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(wait { clock.label == "0:03" && play.label == "Play" })
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(wait { clock.label == "0:08" && play.label == "Play" })
        expand.tap()
        XCTAssertTrue(wait { expand.label == "Show controls" })
        app.typeKey("x", modifierFlags: [])
        XCTAssertTrue(detail.staticTexts["Time to leave."].waitForExistence(timeout: 5))
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(wait { !detail.exists && expand.exists && expand.label == "Show controls" })
        expand.tap()
        XCTAssertTrue(wait { clock.exists && clock.label == "0:08" && play.label == "Play" })
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(wait { clock.label == "0:12" && play.label == "Play" })
        let baseline = openClipDictionary(in: app)
        app.typeKey("x", modifierFlags: [])
        XCTAssertTrue(detail.staticTexts["I kept reading until we reached the station."].waitForExistence(timeout: 5))
        app.typeKey("x", modifierFlags: [])
        XCTAssertTrue(detail.waitForNonExistence(timeout: 5))
        assertDictionaryClosed(in: app, baseline: baseline, playing: false, "X should preserve the manual pause")
        XCTAssertEqual(clock.label, "0:12")
        app.typeKey("b", modifierFlags: [])
        XCTAssertTrue(wait { play.label == "Pause" && ["0:08", "0:09", "0:10"].contains(clock.label) })
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(wait { play.label == "Play" })
    }

    @MainActor func testTranslationHistoryKeysStayInsideThePausedPanel() {
        let app = launchPausedHistoryFixture()
        let ticket = app.scrollViews["translation-detail"].staticTexts["I have my ticket."]
        let departure = app.scrollViews["translation-detail"].staticTexts["Time to leave."]
        app.typeKey("x", modifierFlags: [])
        XCTAssertTrue(departure.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.upArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(ticket.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(departure.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(departure.exists)
        XCTAssertFalse(app.staticTexts["We have arrived."].exists)
        app.typeKey("x", modifierFlags: [])
        XCTAssertTrue(departure.waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.buttons["video-play-pause"].label, "Play")
        XCTAssertEqual(app.staticTexts["video-time"].label, "0:08")
        app.typeKey("x", modifierFlags: [])
        XCTAssertTrue(departure.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.upArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(ticket.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.enter.rawValue, modifierFlags: [])
        assertPlayingEarlierSubtitle(app)
    }

    /// Measure one real foreground pause through two seeks, a dictionary card, and
    /// two translated lines. Closing the player must leave the episode in the library.
    @MainActor func testEpisodeStatisticsFollowPausedStudyToLibrary() throws {
        let app = launchPausedHistoryFixture(waitForListeningTime: true)
        let screen = MediaStatisticsScreen(app: app, medium: .video)
        app.buttons["video-player-options"].tap()
        let statistics = app.buttons["video-study"]
        XCTAssertTrue(statistics.waitForExistence(timeout: 5))
        statistics.tap()
        screen.openEpisode(current: true, titled: "Test Clip")
        let playing = try screen.seconds("playing")
        let paused = try screen.seconds("paused")
        XCTAssertGreaterThan(playing, 0)
        XCTAssertEqual(try screen.value("pauses"), "1")
        screen.done.tap()
        let play = app.buttons["video-play-pause"]
        XCTAssertTrue(wait { play.exists && play.label == "Play" && app.buttons["video-subtitle-list"].isHittable })

        app.buttons["video-subtitle-list"].tap()
        let cue = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "駅に着いた。")).firstMatch
        XCTAssertTrue(cue.waitForExistence(timeout: 5))
        cue.tap()
        XCTAssertTrue(wait { app.staticTexts["video-time"].label == "0:12" && play.label == "Play" })
        let baseline = openClipDictionary(in: app, startingWith: "本")
        app.otherElements["video-dismiss-popup"].tap()
        assertDictionaryClosed(in: app, baseline: baseline, playing: false, "The study pause must survive the lookup")
        let translation = app.buttons["video-translation"]
        XCTAssertTrue(wait { translation.isHittable })
        translation.tap()
        XCTAssertTrue(app.staticTexts["I kept reading until we reached the station."].waitForExistence(timeout: 5))
        app.buttons["translation-previous"].tap()
        XCTAssertTrue(app.scrollViews["translation-detail"].staticTexts["Time to leave."].waitForExistence(timeout: 5))
        app.buttons["video-translation-done"].tap()
        XCTAssertTrue(wait { app.buttons["video-back"].isHittable && play.label == "Play" })
        app.buttons["video-back"].tap()

        let libraryStats = app.buttons["video-library-statistics"]
        XCTAssertTrue(libraryStats.waitForExistence(timeout: 10))
        libraryStats.tap()
        screen.verifyOverviewAndTrends(capture: capture)
        screen.openEpisode(current: false, titled: "Test Clip")
        let total = try screen.seconds("elapsed")
        XCTAssertEqual(try screen.seconds("playing"), playing, "Paused seeks and dictionary use must not earn listening time")
        let finalPause = try screen.seconds("paused")
        XCTAssertGreaterThan(finalPause, paused)
        XCTAssertLessThanOrEqual(abs(total - playing - finalPause), 1, "Total time includes watching and pauses")
        XCTAssertEqual(try screen.value("pauses"), "1", "Browsing the same pause must not count additional stops")
        XCTAssertEqual(try screen.value("word-taps"), "1")
        XCTAssertEqual(try screen.value("lookups"), "1")
        XCTAssertEqual(try screen.value("translations"), "2")
        XCTAssertGreaterThan(try XCTUnwrap(Int(try screen.value("cues"))), 0)
        XCTAssertEqual(try screen.value("seeks"), "2", "Browsing translations must not cause a third seek")
        XCTAssertEqual(try screen.value("completions"), "0", "Leaving early is not a completed episode")
        let touches = try screen.value("inputs")
        XCTAssertGreaterThan(try XCTUnwrap(Int(touches)), 1, "Count touches beyond subtitle word taps")
        screen.done.tap()
        XCTAssertTrue(wait { libraryStats.isHittable && !play.exists })
    }

    /// The fixture uses a new temporary library with only Test Clip. Stop before
    /// sharing anything and verify that clearing the log revokes the prepared export.
    @MainActor func testEpisodeHistoryExportAndClearStayInTheFixture() {
        let app = launchPausedHistoryFixture()
        let screen = MediaStatisticsScreen(app: app, medium: .video)
        app.buttons["video-back"].tap()
        let statistics = app.buttons["video-library-statistics"]
        XCTAssertTrue(statistics.waitForExistence(timeout: 10))
        statistics.tap()
        screen.showEpisodes()
        let episode = app.buttons["video-recent-episode"].firstMatch
        XCTAssertTrue(episode.waitForExistence(timeout: 8))
        XCTAssertTrue(episode.label.contains("Test Clip"), episode.label)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-history-")).count, 0)
        app.buttons["video-episode-history-options"].tap()
        let size = app.descendants(matching: .any)["video-episode-storage"].firstMatch
        XCTAssertTrue(size.waitForExistence(timeout: 5))
        let prepare = app.buttons["video-episode-export"]
        XCTAssertTrue(prepare.waitForExistence(timeout: 5))
        prepare.tap()
        let share = app.buttons["video-episode-share"]
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        app.buttons["video-episode-clear"].tap()
        let confirm = app.buttons["Clear history"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(wait { prepare.exists && !share.exists })
        screen.done.tap()
        XCTAssertTrue(wait { statistics.isHittable })
        statistics.tap()
        screen.showEpisodes()
        let empty = NSPredicate(format: "label CONTAINS %@", "No episode history yet")
        XCTAssertTrue(app.descendants(matching: .any).matching(empty).firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(episode.exists)
        app.segmentedControls.buttons["Overview"].firstMatch.tap()
        screen.verifyAllTimeSection()
        screen.done.tap()
        let movie = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-row-")).firstMatch
        XCTAssertTrue(movie.waitForExistence(timeout: 5))
        XCTAssertTrue(movie.label.contains("Test Clip"))
    }

    /// Stay in one player while moving between a menu, a pushed editor, a
    /// full-screen preview, the transcript and a translation. Each return has
    /// to restore usable controls and the same manually paused decoder.
    @MainActor func testJourneyVideoNestedSettingsAndRecentSubtitles() throws {
        let app = launchPausedHistoryFixture(resetDictionary: true)
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let surface = app.otherElements["video-surface"]
        let session = try XCTUnwrap(output(for: surface)?.session)
        let options = app.buttons["video-player-options"]
        let play = app.buttons["video-play-pause"]
        let clock = app.staticTexts["video-time"]
        func choose(_ identifier: String) {
            XCTAssertTrue(wait { options.isHittable && play.label == "Play" && clock.label == "0:08" })
            XCTAssertEqual(output(for: surface)?.session, session)
            options.tap()
            let item = app.buttons[identifier]
            XCTAssertTrue(wait { item.exists && item.isHittable }, identifier)
            item.tap()
        }

        let delay = app.staticTexts["video-delay-value"]
        let settings = app.navigationBars["Subtitle Settings"]
        choose("video-subtitle-options")
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        app.buttons["video-delay-later"].tap()
        XCTAssertTrue(wait { delay.label == "+0.1 s" })
        app.buttons["Popup Cards"].firstMatch.tap()
        let editor = app.navigationBars["Popup Cards"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let cards = app.segmentedControls["card-type"].buttons
        XCTAssertTrue(cards["Translation"].isSelected)
        cards["Dictionary"].tap()
        XCTAssertTrue(cards["Dictionary"].isSelected)
        app.buttons["card-full-preview"].tap()
        let preview = app.navigationBars["Card preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        // The video reader has a larger default card on an expanded canvas.
        if min(app.frame.width, app.frame.height) >= 600 {
            let sample = app.webViews.containing(.staticText, identifier: "本").firstMatch
            XCTAssertTrue(sample.waitForExistence(timeout: 6))
            XCTAssertEqual(sample.frame.width, min(580, app.frame.width * 0.58), accuracy: 1)
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait { app.frame.width > app.frame.height && preview.buttons["Done"].isHittable })
        preview.buttons["Done"].tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(wait { app.frame.width < app.frame.height && cards["Dictionary"].isSelected })
        editor.buttons.firstMatch.tap()
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.buttons["Done"].tap()

        choose("video-subtitle-options")
        XCTAssertTrue(delay.waitForExistence(timeout: 5))
        XCTAssertEqual(delay.label, "+0.1 s")
        app.buttons["video-delay-earlier"].tap()
        XCTAssertTrue(wait { delay.label == "+0.0 s" })
        settings.buttons["Done"].tap()

        choose("video-recent")
        let detail = app.scrollViews["translation-detail"]
        XCTAssertTrue(detail.staticTexts["Time to leave."].waitForExistence(timeout: 5))
        app.buttons["translation-previous"].tap()
        XCTAssertTrue(detail.staticTexts["I have my ticket."].waitForExistence(timeout: 5))
        let done = app.buttons["video-translation-done"]
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        let list = app.buttons["video-subtitle-list"]
        XCTAssertTrue(wait { list.exists && list.isEnabled && play.label == "Play" && clock.label == "0:08" })
        // XCTest can cache isHittable=false after the translation overlay closes.
        // Tap the visible center and require the actual subtitle sheet to open.
        let target = list.frame
        XCTAssertTrue(app.frame.contains(target) && target.width >= 44 && target.height >= 44)
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: target.midX, dy: target.midY)).tap()
        XCTAssertTrue(app.navigationBars["Subtitles"].waitForExistence(timeout: 5))
        let cue = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "駅に着いた。")).firstMatch
        XCTAssertTrue(cue.waitForExistence(timeout: 5))
        cue.tap()
        XCTAssertTrue(wait { play.isHittable && play.label == "Play" && clock.label == "0:12" })
        XCTAssertEqual(output(for: surface)?.session, session)
        app.buttons["video-back"].tap()
        XCTAssertTrue(app.buttons["video-library-statistics"].waitForExistence(timeout: 10))
    }

    /// The running clock must not rebuild a menu under the user's finger.
    /// Verify output after dismissing picture settings and a pausing sheet.
    @MainActor func testJourneyVideoMenusDuringPlayback() throws {
        let app = launchPausedHistoryFixture()
        let surface = app.otherElements["video-surface"]
        let session = try XCTUnwrap(output(for: surface)?.session)
        let play = app.buttons["video-play-pause"]
        let clock = app.staticTexts["video-time"]
        let audio = ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"] != nil
        func assertPlaying() throws {
            XCTAssertTrue(wait { play.isHittable && play.label == "Pause" })
            let before = try XCTUnwrap(output(for: surface))
            let position = clock.label
            XCTAssertTrue(wait(8) {
                guard let now = output(for: surface) else { return false }
                return now.session == session && now.frames > before.frames + 5 &&
                    (!audio || now.buffers > before.buffers + 5) && clock.label != position
            }, "Player stopped producing output after a menu. \(String(describing: surface.value))")
        }
        // The fixture starts at 0:08. Even a 16-second clip must leave time
        // for menu animations, so run at half speed and restart each lap.
        app.buttons["Back 10 seconds"].tap()
        XCTAssertTrue(wait { clock.label == "0:00" && play.label == "Play" })
        app.buttons["video-playback-speed"].tap()
        let halfSpeed = app.buttons["\(0.5.formatted())×"].firstMatch
        XCTAssertTrue(halfSpeed.waitForExistence(timeout: 5))
        halfSpeed.tap()
        XCTAssertTrue(wait { !halfSpeed.exists && play.isHittable && play.label == "Play" })
        play.tap()
        for _ in 0..<2 {
            try assertPlaying()
            let opened = clock.label
            app.buttons["video-player-options"].tap()
            let picture = app.buttons["video-picture-options"]
            XCTAssertTrue(picture.waitForExistence(timeout: 5))
            // A native menu can hide the underlying clock from accessibility.
            // Keep it open over a full second of media time at half speed.
            let ready = Date().addingTimeInterval(2.1)
            XCTAssertTrue(wait { Date() >= ready && picture.isHittable })
            picture.tap()
            let panel = app.navigationBars["Picture & Zoom"]
            XCTAssertTrue(panel.waitForExistence(timeout: 5))
            let original = app.buttons["video-crop-original"]
            XCTAssertTrue(wait { original.isHittable && original.isEnabled })
            original.tap()
            XCTAssertTrue(wait { original.value as? String == "Selected" })
            panel.buttons["Done"].tap()
            XCTAssertTrue(wait { play.isHittable && clock.label != opened })
            try assertPlaying()
            app.buttons["video-subtitle-list"].tap()
            let transcript = app.navigationBars["Subtitles"]
            XCTAssertTrue(transcript.waitForExistence(timeout: 5))
            let first = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "電車が来た。")).firstMatch
            XCTAssertTrue(first.waitForExistence(timeout: 5))
            first.tap()
            XCTAssertTrue(wait { play.isHittable && play.label == "Pause" &&
                ["0:00", "0:01", "0:02"].contains(clock.label) })
        }
        try assertPlaying()
        play.tap()
        XCTAssertTrue(wait { play.label == "Play" })
        XCTAssertEqual(output(for: surface)?.session, session)
        app.buttons["video-back"].tap()
        XCTAssertTrue(app.buttons["video-library-statistics"].waitForExistence(timeout: 10))
    }

    /// Follow a word lookup into history, replay a different line, then switch
    /// apps. Returning from Home is a normal interruption, not an Anki handoff.
    @MainActor func testSessionVideoLookupToRotatedReplayAndInterruptedPlayback() throws {
        let app = launchPausedHistoryFixture()
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let surface = app.otherElements["video-surface"]
        let clock = app.staticTexts["video-time"]
        let play = app.buttons["video-play-pause"]
        let realClip = ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"] != nil
        func requireOutput(_ session: UUID) throws {
            XCTAssertTrue(wait { play.exists && play.label == "Pause" })
            let before = try XCTUnwrap(output(for: surface))
            let position = clock.label
            XCTAssertTrue(wait(8) {
                guard let now = output(for: surface) else { return false }
                return now.session == session && now.frames >= before.frames + 8 &&
                    (!realClip || now.buffers >= before.buffers + 8) && clock.label != position
            }, "Expected fresh video and audio from the same decoder. \(String(describing: surface.value))")
        }

        let original = try XCTUnwrap(output(for: surface)).session
        app.buttons["Next subtitle"].tap()
        XCTAssertTrue(wait { play.label == "Play" && clock.label == "0:12" })
        openClipDictionary(in: app)
        let translate = app.buttons["video-translation"]
        XCTAssertTrue(wait { translate.isHittable && app.frame.contains(translate.frame) })
        translate.tap()
        let detail = app.scrollViews["translation-detail"]
        XCTAssertTrue(detail.staticTexts["I kept reading until we reached the station."].waitForExistence(timeout: 5))
        let earlier = app.buttons["translation-previous"]
        let replay = app.buttons["play-translation-subtitle"]
        earlier.tap()
        XCTAssertTrue(detail.staticTexts["Time to leave."].waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait { app.frame.width > app.frame.height && earlier.isHittable && replay.isHittable })
        XCTAssertTrue(app.frame.contains(replay.frame) && !earlier.frame.intersects(replay.frame))
        earlier.tap()
        let ticket = detail.staticTexts["I have my ticket."]
        XCTAssertTrue(ticket.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(wait { app.frame.width < app.frame.height && ticket.exists && replay.isHittable })
        replay.tap()
        XCTAssertTrue(wait { !detail.exists && play.exists && ["0:03", "0:04", "0:05"].contains(clock.label) })
        XCTAssertFalse(app.otherElements["video-dismiss-popup"].exists)
        try requireOutput(original)
        let picture = app.buttons["video-tap-toggle"]
        picture.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.35)).tap()
        XCTAssertTrue(wait { play.label == "Play" })
        let paused = clock.label

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(wait { app.state == .runningBackground || app.state == .runningBackgroundSuspended })
        app.activate()
        XCTAssertTrue(wait(20) {
            play.exists && play.label == "Play" && clock.label == paused && surface.exists &&
                (surface.value as? String)?.hasPrefix("Video rendered") == true
        }, "An ordinary interruption must restore a paused frame at \(paused)")
        let recovered = try XCTUnwrap(output(for: surface)).session
        // A track is loaded but no line has started after rewinding. Settings
        // must remain available while the empty history action is disabled.
        app.buttons["Back 10 seconds"].tap()
        XCTAssertTrue(wait { clock.label == "0:00" && play.label == "Play" })
        app.buttons["video-player-options"].tap()
        let recent = app.buttons["video-recent"]
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertFalse(recent.isEnabled)
        app.buttons["video-subtitle-options"].tap()
        let settings = app.navigationBars["Subtitle Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.buttons["Done"].tap()
        XCTAssertTrue(wait { play.isHittable && play.label == "Play" && clock.label == "0:00" })
        XCTAssertFalse(app.otherElements["video-dismiss-popup"].exists)
        play.tap()
        try requireOutput(recovered)
        play.tap()
        XCTAssertTrue(wait { play.label == "Play" })
        app.buttons["video-back"].tap()
        XCTAssertTrue(app.buttons["video-library-statistics"].waitForExistence(timeout: 10))
    }

    @MainActor func testTranslationToolsLeavePausedPlaybackInPlace() {
        let app = launchPausedHistoryFixture()
        let options = app.buttons["video-player-options"]
        for (action, title) in [("video-study", "Video statistics"), ("video-prepare", "Prepare translations"),
                                ("video-history", "Translation history"), ("video-translate-frame", "Translate frame")] {
            XCTAssertTrue(wait { options.isHittable })
            options.tap()
            let item = app.buttons[action]
            XCTAssertTrue(item.waitForExistence(timeout: 4), "Missing \(action)")
            item.tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 8))
            if action == "video-translate-frame" {
                XCTAssertTrue(app.descendants(matching: .any)["captured-frame-preview"].waitForExistence(timeout: 10))
            } else if action == "video-history" {
                XCTAssertTrue(app.buttons["video-history-export"].waitForExistence(timeout: 5))
            }
            app.buttons[action == "video-study" ? "video-statistics-done" : "Done"].firstMatch.tap()
            XCTAssertTrue(wait { options.isHittable && app.buttons["video-play-pause"].label == "Play"
                && app.staticTexts["video-time"].label == "0:08" })
        }
    }
    #endif

    @MainActor func testReportingFromThePlayerPausesAndAllowsManualResume() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        let movie = ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"]
        if let movie {
            app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_FILES"] =
                String(decoding: try JSONEncoder().encode([movie]), as: UTF8.self)
        }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        if movie == nil {
            let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-row-")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 60))
            row.tap()
        }
        let surface = app.otherElements["video-surface"]
        let play = app.buttons["video-play-pause"]
        XCTAssertTrue(surface.waitForExistence(timeout: 30))
        XCTAssertTrue(wait(15) { (surface.value as? String)?.hasPrefix("Video rendered") == true && play.label == "Pause" })
        let frame = surface.frame
        app.buttons["video-player-options"].tap()
        app.buttons["Report a Bug"].firstMatch.tap()
        let close = app.buttons["close-bug-report"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        app.buttons["bug-report-capture"].tap()
        let preview = app.buttons["bug-report-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        preview.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        app.buttons["bug-report-remove"].tap()
        close.tap()
        XCTAssertTrue(wait { play.exists && play.label == "Play" })
        let clock = app.staticTexts["video-time"]
        let paused = clock.label
        play.tap()
        XCTAssertTrue(wait { play.label == "Pause" && clock.label != paused })
        if movie == nil {
            assertClipAdvances(surface, in: app, frame: frame, "after reporting")
        } else {
            let picture = surface.screenshot().pngRepresentation
            XCTAssertTrue(wait { surface.screenshot().pngRepresentation != picture })
            assertSamePictureFrame(surface, frame, "after reporting")
        }
        play.tap()
    }

    /// A generated clip plays in the player, a tapped subtitle word pauses it and opens the
    /// reader's dictionary card, and closing the card carries on from where it stopped.
    @MainActor func testVideoPlaysAndASubtitleWordOpensTheDictionary() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launch()
        XCUIDevice.shared.orientation = .portrait

        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-row-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(row.label.contains("Test Clip"), row.label)
        XCTAssertTrue(row.label.contains("Japanese subtitles"), "The subtitle file added with the clip belongs to it: \(row.label)")
        capture(app, "video-library")
        row.tap()

        let surface = app.otherElements["video-surface"]
        XCTAssertTrue(surface.waitForExistence(timeout: 20), app.debugDescription)
        let play = app.buttons["video-play-pause"]
        XCTAssertTrue(wait { play.label == "Pause" }, "An opened video starts playing.")
        assertPictureFillsItsPlace(surface, in: app, "when the video opens")

        let subtitle = app.webViews["current-subtitle"]
        XCTAssertTrue(subtitle.waitForExistence(timeout: 15), app.debugDescription)
        capture(app, "video-playing")
        let original = surface.frame
        let dismiss = app.otherElements["video-dismiss-popup"]
        for attempt in 1...3 {
            let baseline = openClipDictionary(in: app)
            if attempt == 1 { capture(app, "video-dictionary") }
            // Directly pressing Play while the card is open also clears the lookup.
            if attempt == 3 { play.tap() } else { dismiss.tap() }
            assertDictionaryClosed(in: app, baseline: baseline, playing: true,
                                   "Closing dictionary \(attempt) must resume a playing video and remove the card")
            assertClipAdvances(surface, in: app, frame: original, "after dictionary \(attempt)")
        }
        capture(app, "video-resumed")

        play.tap()
        XCTAssertTrue(wait { play.label == "Play" })
        app.buttons["video-subtitle-delay"].tap()
        XCTAssertTrue(app.buttons["video-delay-later"].waitForExistence(timeout: 5))
        app.buttons["video-delay-later"].tap()
        XCTAssertTrue(wait { app.staticTexts["video-delay-value"].label == "+0.1 s" }, app.staticTexts["video-delay-value"].label)
        capture(app, "video-subtitle-settings")
        app.buttons["Done"].tap()
        app.buttons["video-back"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Leaving the player returns to the list.")
    }

    #if targetEnvironment(simulator)
    /// The movie is initially left of center, crosses the ice to the right,
    /// then returns. Check its visible position, independently of VLC's clock.
    @MainActor func testBundledVideoShowsTheRightFrameOnSuccessivePausedSeeks() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HOSHI_TEST_BUNDLED_MEDIA"] == "1")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_SAMPLE"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-row-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60))
        row.tap()
        let surface = app.otherElements["video-surface"]
        let play = app.buttons["video-play-pause"]
        XCTAssertTrue(app.buttons["video-translation"].waitForExistence(timeout: 30))
        XCTAssertTrue(wait { play.label == "Pause" })
        app.buttons["video-tap-toggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4)).tap()
        XCTAssertTrue(wait { play.label == "Play" })
        let clock = app.staticTexts["video-time"]
        let original = surface.frame
        // Slider drag positions vary with the device width. Use exact transport
        // steps here and verify both the timestamp and the decoded picture.
        for target in [0, 10, 0, 10, 0] {
            let action = app.buttons[target == 0 ? "Back 10 seconds" : "Forward 10 seconds"]
            XCTAssertTrue(wait { action.isHittable })
            action.tap()
            let expected = target == 0 ? "0:00" : "0:10"
            var x: Double?
            let correct = wait(6) {
                guard clock.label == expected, play.label == "Play" else { return false }
                x = self.penguinPosition(surface)
                guard let x else { return false }
                return target == 0 ? x < 0.40 : x > 0.60
            }
            print("Welcome paused at", clock.label, "penguin x", x as Any)
            if !correct { capture(app, "welcome-stale-paused-picture") }
            XCTAssertTrue(correct, "Seek to \(expected) at \(clock.label) left penguin at \(String(describing: x))")
            XCTAssertEqual(play.label, "Play")
            assertSamePictureFrame(surface, original, "after pausing and seeking")
        }
        play.tap()
        XCTAssertTrue(wait(10) {
            guard let x = self.penguinPosition(surface) else { return false }
            return play.label == "Pause" && x > 0.48
        }, "The penguin must visibly cross the ice after resuming")
    }

    @MainActor private func penguinPosition(_ surface: XCUIElement) -> Double? {
        guard surface.exists, let image = surface.screenshot().image.cgImage else { return nil }
        // The middle band contains the penguin’s dark grey outline. Ignore
        // the red gate, black letterboxing, white ice and controls.
        let width = 96, height = 54
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        return rgba.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) -> Double? in
            guard let context = CGContext(data: target.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            var sum = 0, count = 0
            for y in 21..<36 {
                for x in 5..<91 {
                    let i = 4 * (width * y + x)
                    let r = Int(target[i]), g = Int(target[i+1]), b = Int(target[i+2])
                    let peak = max(r, g, b)
                    guard (36...161).contains(peak), peak - min(r, g, b) < 38 else { continue }
                    count += 1
                    sum += x
                }
            }
            return count >= 18 ? Double(sum) / Double(width * count) : nil
        }
    }

    /// Reproduce a manual pause followed by several lookups on the shipped H.264/AAC movie.
    /// Only the dictionary entries are synthetic. VLC sends audio to its silent test output.
    @MainActor func testBundledVideoResumesAfterMultipleWordLookupsWhileManuallyPaused() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HOSHI_TEST_BUNDLED_MEDIA"] == "1",
                          "Enable the optional welcome media in this build.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_SAMPLE"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()

        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-row-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(row.label.contains("Welcome to Seiun"), row.label)
        row.tap()
        let play = app.buttons["video-play-pause"]
        let surface = app.otherElements["video-surface"]
        let clock = app.staticTexts["video-time"]
        XCTAssertTrue(app.buttons["video-translation"].waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(wait { play.label == "Pause" })
        // On launch, iPadOS can cover the bottom controls with its hidden-window banner.
        app.buttons["video-tap-toggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4)).tap()
        XCTAssertTrue(wait { play.label == "Play" })

        // On a slow runner the transport tap may land after the short opening cue.
        let first = app.webViews["current-subtitle"].staticTexts.matching(NSPredicate(format: "label BEGINSWITH '日'")).firstMatch
        if !first.waitForExistence(timeout: 2) {
            app.buttons["video-subtitle-list"].tap()
            let intro = app.buttons.matching(NSPredicate(format: "label CONTAINS '日本語にどっぷり'")).firstMatch
            XCTAssertTrue(intro.waitForExistence(timeout: 10), app.debugDescription)
            intro.tap()
            XCTAssertTrue(first.waitForExistence(timeout: 10), app.debugDescription)
        }
        XCTAssertTrue(wait { play.isHittable && play.label == "Play" })
        let pausedAt = clock.label
        let original = surface.frame
        let dismiss = app.otherElements["video-dismiss-popup"]
        for initial in ["日", "浸", "星"] {
            let baseline = openClipDictionary(in: app, startingWith: initial)
            dismiss.tap()
            assertDictionaryClosed(in: app, baseline: baseline, playing: false,
                                   "Closing the lookup for \(initial) must preserve the manual pause")
            XCTAssertEqual(clock.label, pausedAt)
            assertSamePictureFrame(surface, original, "after looking up \(initial)")
        }

        let before = try XCTUnwrap(output(for: surface), "Missing output counters in \(String(describing: surface.value))")
        play.tap()
        XCTAssertTrue(wait(12) {
            guard let now = output(for: surface) else { return false }
            return now.session == before.session && now.frames >= before.frames + 8 && now.buffers >= before.buffers + 8
                && play.label == "Pause" && clock.label != pausedAt
        }, "The same player must resume picture and audio. Before \(before), now \(String(describing: surface.value))")
        assertSamePictureFrame(surface, original, "after pressing Play following manual lookups")
        capture(app, "welcome-video-resumed-after-manual-lookups")
    }
    #endif

    /// Imported translations follow the Japanese cue. Opening one preserves the viewer’s
    /// playback intent, and changing lines while a dictionary card is open clears the card.
    @MainActor func testVideoTranslationAndLookupFollowTheCurrentSubtitle() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_SIZE"] = "144x256"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_TRANSLATIONS"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        // All three files selected at once should open the translated video without another tap.

        let reveal = app.buttons["video-translation"]
        let done = app.buttons["video-translation-done"]
        let play = app.buttons["video-play-pause"]
        let subtitle = app.webViews["current-subtitle"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(wait { play.label == "Pause" && reveal.isHittable })
        XCTAssertTrue(subtitle.waitForExistence(timeout: 10))
        // The cover display of a folded Duo keeps a column beside the app for the clock.
        let available = app.buttons["video-tap-toggle"].frame.width
        XCTAssertGreaterThan(available, app.windows.firstMatch.frame.width * 0.8)
        XCTAssertGreaterThanOrEqual(subtitle.frame.width + reveal.frame.width + 8,
                                    min(452, available) - 42,
                                    "Use available width for subtitles and their translation button")
        XCTAssertTrue(wait { abs(reveal.frame.maxY - subtitle.frame.maxY - 4) < 2
            && reveal.frame.minX > subtitle.frame.midX && app.frame.contains(reveal.frame) },
            "Translate must sit beside the current line in portrait")
        capture(app, "video-caption-portrait")
        let english = app.staticTexts["I read a book."]
        XCTAssertFalse(english.exists, "Translations must not appear over the playing picture")
        reveal.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(english.waitForExistence(timeout: 5), app.debugDescription)
        capture(app, "video-translation")
        done.tap()
        XCTAssertTrue(wait { play.isHittable && play.label == "Pause" }, "Closing a translation resumes playback")

        XCTAssertTrue(wait { !english.exists }, "Closing the panel must hide the translation")
        let surface = app.otherElements["video-surface"]
        assertClipAdvances(surface, in: app, frame: surface.frame, "after translating a portrait video")
        play.tap()
        XCTAssertTrue(wait { play.label == "Play" })
        XCTAssertFalse(english.exists, "Pausing the player must not reveal the translation")
        let controls = app.buttons["video-toggle-controls"]
        controls.tap()
        XCTAssertTrue(wait { controls.label == "Show controls" && !app.buttons["video-back"].exists &&
            reveal.isHittable && abs(reveal.frame.maxY - subtitle.frame.maxY - 4) < 2 },
            "Expanding hides the transport and keeps Translate aligned. \(controls.label) \(subtitle.frame) \(reveal.frame)")
        XCTAssertFalse(app.buttons["video-play-pause"].exists && app.buttons["video-play-pause"].isHittable,
                       "The hidden transport cannot receive a tap")
        reveal.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        // Resolve the restored control after the modal accessibility tree is gone.
        let restore = app.buttons["video-toggle-controls"]
        XCTAssertTrue(wait { !done.exists && restore.exists && restore.label == "Show controls"
            && restore.frame.width >= 44 && app.frame.contains(restore.frame) })
        let center = restore.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: center.midX, dy: center.midY)).tap()
        // The transport is removed from the view tree while expanded.
        XCTAssertTrue(wait { play.exists && play.label == "Play" && app.frame.contains(play.frame) },
                      "Paused playback must stay paused after showing controls at \(center)")

        XCTAssertTrue(wait { !english.exists })
        app.buttons["video-subtitle-list"].tap()
        let closeList = app.buttons["Done"]
        XCTAssertTrue(closeList.waitForExistence(timeout: 5))
        XCTAssertFalse(english.exists, "The subtitle list should only show source text")
        closeList.tap()
        XCTAssertTrue(wait { play.label == "Play" && app.frame.contains(play.frame) })

        let word = subtitle.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "本")).firstMatch
        XCTAssertTrue(word.waitForExistence(timeout: 10), app.debugDescription)
        word.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.75)).tap()
        let dismiss = app.otherElements["video-dismiss-popup"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 10))
        let card = app.webViews.matching(NSPredicate(format: "identifier != %@", "current-subtitle")).firstMatch
        XCTAssertTrue(wait { card.exists && card.frame.maxY <= subtitle.frame.minY && reveal.isHittable },
                      "The dictionary must leave readings and Translate accessible")
        capture(app, "video-caption-dictionary")
        let initialButton = reveal.frame
        // This fixture only knows 本. Tap another word and switch back without dismissing.
        subtitle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).tap()
        let missing = app.staticTexts["video-no-match"]
        XCTAssertTrue(missing.waitForExistence(timeout: 5))
        XCTAssertEqual(initialButton, reveal.frame, "A failed lookup must not move Translate")
        word.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.75)).tap()
        XCTAssertTrue(wait { !missing.exists && card.exists && reveal.isHittable })
        reveal.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(english.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(wait { play.label == "Play" && app.frame.contains(play.frame) && !dismiss.exists })
        word.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.75)).tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 10))
        let next = app.buttons["Next subtitle"]
        XCTAssertTrue(wait { next.isHittable }, app.debugDescription)
        next.tap()
        XCTAssertTrue(wait { !dismiss.exists && !reveal.exists }, "The new line has no translation or lookup")
        XCTAssertTrue(wait { play.label == "Play" })
        let unsaved = app.buttons["video-translate-unsaved"]
        XCTAssertTrue(wait { unsaved.exists && unsaved.isHittable &&
            subtitle.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "日")).firstMatch.exists })
        unsaved.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["video-translate-line"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(english.exists, "A missing translation never shows the previous line’s answer")
        done.tap()
        XCTAssertTrue(wait { !done.exists && play.label == "Play" && unsaved.exists &&
            unsaved.frame.width >= 44 && app.frame.contains(unsaved.frame) }, app.debugDescription)
        // Verify a physical second tap rather than relying on a cached accessibility hit test.
        let target = unsaved.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: target.midX, dy: target.midY)).tap()
        XCTAssertTrue(app.buttons["video-translate-line"].waitForExistence(timeout: 5), app.debugDescription)
        done.tap()
        XCTAssertTrue(wait { !done.exists && play.label == "Play" })

        if let path = ProcessInfo.processInfo.environment["HOSHI_VIDEO_FIXTURES"] {
            app.terminate()
            let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
            let movies = files.filter { ["mp4", "webm", "mkv"].contains($0.pathExtension.lowercased()) }
            XCTAssertFalse(movies.isEmpty)
            for video in movies {
                let stem = video.deletingPathExtension().lastPathComponent
                let selection = files.filter { $0.lastPathComponent.hasPrefix(stem + ".") }.map(\.path).sorted()
                XCTAssertEqual(selection.count, 3)
                app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_FILES"] = String(decoding: try JSONEncoder().encode(selection), as: UTF8.self)
                app.launch()
                let surface = app.otherElements["video-surface"]
                XCTAssertTrue(surface.waitForExistence(timeout: 60), app.debugDescription)
                XCTAssertTrue(wait(20) { (surface.value as? String)?.hasPrefix("Video rendered") == true && play.label == "Pause" })
                XCTAssertTrue(reveal.waitForExistence(timeout: 15), app.debugDescription)
                XCTAssertTrue(subtitle.waitForExistence(timeout: 10))
                let clock = app.staticTexts["video-time"]
                let start = clock.label
                XCTAssertTrue(wait { clock.label != start })
                let portrait = app.windows.firstMatch.frame
                XCTAssertGreaterThan(portrait.height, portrait.width, "Verify the imported file in portrait")
                XCTAssertFalse(done.exists)
                capture(app, "playing-\(video.pathExtension)")
                reveal.tap()
                XCTAssertTrue(done.waitForExistence(timeout: 5), app.debugDescription)
                capture(app, "translated-\(video.pathExtension)")
                done.tap()
                XCTAssertTrue(wait { !done.exists && play.label == "Pause" })
                capture(app, "closed-\(video.pathExtension)")
                // Optional fixture check for files with default embedded subtitles later in the movie.
                if let target = ProcessInfo.processInfo.environment["HOSHI_VIDEO_CHECK_TIME"] {
                    XCTAssertTrue(wait(35) { clock.label == target }, "Did not reach the requested subtitle check")
                    play.tap()
                    XCTAssertTrue(wait { play.label == "Play" })
                    XCTAssertFalse(done.exists)
                    capture(app, "embedded-\(video.pathExtension)")
                }
                app.terminate()
            }
        }
    }

    @MainActor func testSameCueSeeksCancelDictionaryResumeIntent() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_TRANSLATIONS"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let play = app.buttons["video-play-pause"]
        let translate = app.buttons["video-translation"]
        let forward = app.buttons["Forward 10 seconds"]
        XCTAssertTrue(translate.waitForExistence(timeout: 60))
        let surface = app.otherElements["video-surface"]
        let original = surface.frame
        // Check playback before touching the bottom row. On iPad the window switcher banner
        // can intercept the first tap even while XCTest reports the underlying button as hittable.
        assertClipAdvances(surface, in: app, frame: original, "before the first seek")
        XCTAssertTrue(wait(10) { play.label == "Pause" && translate.isHittable && forward.isHittable })
        let start = try XCTUnwrap(clipBrightness(surface))
        forward.tap()
        XCTAssertTrue(wait(8) {
            guard let level = clipBrightness(surface), level >= start + 12 else { return false }
            return play.label == "Pause" && translate.isHittable
        }, "Forward must advance the picture and preserve play and Translate")
        assertClipAdvances(surface, in: app, frame: original, "after seeking while playing")
        let seeks: [(direction: Int, seek: () -> Void)] = [
            (1, { forward.tap() }),
            (-1, { app.buttons["Back 10 seconds"].tap() }),
            (0, { app.sliders["Video position"].adjust(toNormalizedSliderPosition: 0.4) })
        ]
        for (direction, seek) in seeks {
            var priorLevel: Int?
            XCTAssertTrue(wait(10) {
                priorLevel = clipBrightness(surface)
                return priorLevel != nil
            }, "A picture must be visible before seeking")
            let before = try XCTUnwrap(priorLevel)
            let baseline = openClipDictionary(in: app)
            seek()
            assertDictionaryClosed(in: app, baseline: baseline, playing: false,
                                   "A seek within the same subtitle clears the lookup without resuming")
            XCTAssertTrue(wait { translate.isHittable }, "Translate must remain available on the same cue")
            let clock = app.staticTexts["video-time"].label
            let seconds = try XCTUnwrap(Int(clock.split(separator: ":").last ?? ""))
            // The 60-second clip has a known linear ramp. A stale intermediate
            // frame can move in the right direction without reaching its target.
            let expected = 110 + Int(130 * (Double(seconds) + 0.5) / 60)
            var levels: [Int] = []
            let moved = wait(8) {
                guard let after = clipBrightness(surface) else { return false }
                if levels.last != after { levels.append(after) }
                return abs(after - expected) <= 6 && (direction == 0 || (after - before) * direction >= 8)
            }
            XCTAssertTrue(moved, "A seek to \(clock) must display \(expected). Before \(before), after \(levels)")
        }

        // There is no earlier line while the first cue is active. Previous still
        // dismisses the lookup, but must not restart the cue or resume playback.
        let previous = app.buttons["Previous subtitle"]
        let clock = app.staticTexts["video-time"]
        let firstTime = clock.label
        let firstLevel = try XCTUnwrap(clipBrightness(surface))
        let baseline = openClipDictionary(in: app)
        previous.tap()
        assertDictionaryClosed(in: app, baseline: baseline, playing: false,
                               "Previous on the first cue must dismiss the lookup")
        XCTAssertEqual(clock.label, firstTime)
        XCTAssertEqual(try XCTUnwrap(clipBrightness(surface)), firstLevel, accuracy: 2)
        XCTAssertTrue(translate.isHittable)

        // Exercise actual jumps in both directions. The frame, time and
        // translation control must all agree on the destination while paused.
        app.buttons["Next subtitle"].tap()
        XCTAssertTrue(wait(8) {
            guard let level = clipBrightness(surface), level >= firstLevel + 8,
                  abs(level - 223) <= 6 else { return false }
            return clock.label == "0:52" && play.label == "Play" && app.buttons["video-translate-unsaved"].isHittable
        }, "Next must show the untranslated second line and its paused picture")
        previous.tap()
        XCTAssertTrue(wait(8) {
            guard let level = clipBrightness(surface), abs(level - 111) <= 6 else { return false }
            return clock.label == "0:00" && play.label == "Play" && translate.isHittable
        }, "Previous from the second line must show the first line and its paused picture")
        play.tap()
        XCTAssertTrue(wait { play.label == "Pause" })
        assertClipAdvances(surface, in: app, frame: original, "after repeated paused dictionary seeks")
    }

    @MainActor func testOneTranslationButtonForOverlappingCuesInLandscape() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_TRANSLATIONS"] = "overlap"
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        app.launch()
        let captions = app.webViews.matching(identifier: "current-subtitle")
        let translate = app.buttons.matching(identifier: "video-translation")
        XCTAssertTrue(wait(60) { captions.count == 2 && translate.count == 1 && translate.firstMatch.isHittable })
        let button = translate.firstMatch
        let firstText = "I read a book."
        let secondText = "I study Japanese in the school library."
        // The recent-subtitles sidebar keeps both previews visible when browsing
        // an older cue. Only the detail pane should change as the user navigates.
        let detail = app.scrollViews["translation-detail"]
        let first = detail.staticTexts[firstText]
        let second = detail.staticTexts[secondText]
        XCTAssertFalse(app.staticTexts[firstText].exists || app.staticTexts[secondText].exists)
        capture(app, "video-overlap-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait { app.frame.width > app.frame.height && button.isHittable })
        let longLine = captions.element(boundBy: 1)
        XCTAssertTrue(wait { longLine.frame.width >= app.buttons["video-tap-toggle"].frame.width - 74 },
                      "Even on large iPads the long line uses all available width beside Translate")
        XCTAssertTrue(wait { button.frame.minX >= longLine.frame.maxX
            && app.frame.contains(button.frame) && button.frame.minY > captions.firstMatch.frame.minY })
        capture(app, "video-overlap-landscape")
        button.tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5) && second.waitForExistence(timeout: 5))
        let older = app.buttons["translation-previous"]
        let newer = app.buttons["translation-next"]
        XCTAssertFalse(newer.isEnabled)
        older.tap()
        XCTAssertTrue(wait { first.exists && !second.exists && !older.isEnabled })
        #if !SEIUN_MAC_BUILD
        let recent = app.scrollViews["recent-subtitles"]
        if recent.exists {
            XCTAssertTrue(recent.buttons.allElementsBoundByIndex.contains { ($0.value as? String) == secondText },
                          "Browsing an earlier cue should preserve the second preview in history.")
        }
        #endif
        newer.tap()
        XCTAssertTrue(wait { first.exists && second.exists && !newer.isEnabled },
                      "Returning to the paused moment must restore both overlapping translations")
        older.tap()
        XCTAssertTrue(wait { first.exists && !second.exists && !older.isEnabled })
        app.buttons["translation-return-to-pause"].tap()
        XCTAssertTrue(wait { first.exists && second.exists && !newer.isEnabled })
        app.buttons["video-translation-done"].tap()
        XCTAssertTrue(wait { button.isHittable && !detail.exists &&
            !app.staticTexts[firstText].exists && !app.staticTexts[secondText].exists })
    }

    /// Turning the device resizes the picture. VLC attaches its own view to the surface late, and
    /// one that keeps its old size shows the picture shifted or cut off while the layout is right.
    @MainActor func testPictureFillsItsPlaceAfterTurningTheDevice() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launch()
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }

        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-row-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60), app.debugDescription)
        row.tap()
        let surface = app.otherElements["video-surface"]
        XCTAssertTrue(surface.waitForExistence(timeout: 20), app.debugDescription)
        assertPictureFillsItsPlace(surface, in: app, "upright")
        let upright = surface.frame, phone = app.frame.width < 600
        openClipDictionary(in: app)

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait { app.frame.width > app.frame.height }, "The player turns with the device.")
        XCTAssertTrue(wait { surface.frame.width > upright.width + 1 }, "A wider screen gives a larger picture: \(surface.frame)")
        let toggle = app.buttons["video-tap-toggle"]
        XCTAssertTrue(wait { !app.otherElements["video-dismiss-popup"].exists && toggle.exists && toggle.label == "Play video" },
                      "Rotation clears the dictionary selection without resuming it")
        assertPictureFillsItsPlace(surface, in: app, "on its side")
        let landscape = surface.frame
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.35)).tap()
        XCTAssertTrue(wait { toggle.label == "Pause video" }, "Tapping the picture resumes in landscape")
        assertClipAdvances(surface, in: app, frame: landscape, "after rotating during a lookup")
        XCTAssertTrue(app.webViews["current-subtitle"].waitForExistence(timeout: 10), "Subtitles stay on screen: \(app.debugDescription)")
        capture(app, "video-landscape")
        let play = app.buttons["video-play-pause"]
        if !play.exists || !play.isHittable {
            // A phone on its side gives the screen to the picture; one button brings the controls back.
            app.buttons["video-toggle-controls"].tap()
            let restored = app.buttons["video-play-pause"]
            XCTAssertTrue(wait { restored.exists && restored.label == "Pause" && app.frame.contains(restored.frame) },
                          "Play control must be visible after expanding the controls: \(app.debugDescription)")
            assertPictureFillsItsPlace(surface, in: app, "on its side with the controls shown")
            capture(app, "video-landscape-controls")
            // Rotation can leave XCTest reporting the old hidden state for isHittable.
            // Prove the actual visible button handles taps in both directions.
            restored.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(wait { restored.label == "Play" }, "Tapping the restored control must pause playback.")
            restored.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(wait { restored.label == "Pause" }, "A second tap must resume playback.")
        }

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(wait { app.frame.height > app.frame.width })
        assertPictureFillsItsPlace(surface, in: app, "upright again")
        assertClipAdvances(surface, in: app, frame: upright, "after returning to portrait")

        // Only the player turns on an iPhone. Left sideways, the rest of the app comes back upright.
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait { app.frame.width > app.frame.height })
        if !app.buttons["video-back"].isHittable { app.buttons["video-toggle-controls"].tap() }
        XCTAssertTrue(wait { app.buttons["video-back"].isHittable }, app.debugDescription)
        app.buttons["video-back"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Leaving the player returns to the list.")
        if phone {
            XCTAssertTrue(wait(10) { app.frame.height > app.frame.width }, "The list is upright on a phone held sideways: \(app.frame)")
            capture(app, "video-list-after-landscape")
        }
    }

    /// A single ordinary library session. In particular, avoid relaunching in a
    /// player fixture, which would hide stale sheets and tab navigation state.
    @MainActor func testSessionReadWatchAndReturnToBook() throws {
        continueAfterFailure = false
        let path = ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"] ?? ""
        try XCTSkipIf(path.isEmpty, "Supply a local video with audio via --ui-journeys.")
        let files = FileManager.default
        let source = URL(fileURLWithPath: path)
        let name = "Study-" + UUID().uuidString
        let clip = files.temporaryDirectory.appendingPathComponent(name).appendingPathExtension(source.pathExtension)
        try files.copyItem(at: source, to: clip)
        defer { try? files.removeItem(at: clip) }

        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_OUTPUT"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_ZOOM"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_LIBRARY_MOVIE"] = clip.path
        app.launchEnvironment["HOSHI_MANGA_STARTUP_TRACE"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_MANGA_LOOKUP"] = "1"
        app.launchArguments += ["-mangaSingleTapLookup", "NO", "-mangaShowCopyButton", "YES"]
        app.launch()
        defer { app.terminate() }
        XCUIDevice.shared.orientation = .portrait
        let book = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "IDB Zoom Fixture")).firstMatch
        let viewport = app.descendants(matching: .any)["manga-viewport-probe"].firstMatch
        let back = app.buttons["manga-back"]
        XCTAssertTrue(book.waitForExistence(timeout: 15))
        book.tap()
        XCTAssertTrue(wait(10) { viewport.exists && viewport.label.contains("page=1;") })
        app.buttons["manga-options-menu"].tap()
        app.buttons["Go to page"].tap()
        let page = app.textFields["manga-go-to-page-field"]
        XCTAssertTrue(page.waitForExistence(timeout: 4))
        page.tap()
        page.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: (page.value as? String)?.count ?? 0) + "2")
        app.buttons["manga-go-to-page-confirm"].tap()
        XCTAssertTrue(wait { viewport.label.contains("page=2;") })
        back.tap()
        XCTAssertTrue(wait { !viewport.exists && book.isHittable })

        app.hoshiTabButton("Video").tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "video-row-", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30))
        row.tap()
        let surface = app.otherElements["video-surface"]
        let playback = app.buttons["video-play-pause"]
        XCTAssertTrue(surface.waitForExistence(timeout: 30))
        if #available(iOS 26, *) {
            let later = app.buttons["Not now"]
            XCTAssertTrue(later.waitForExistence(timeout: 8))
            later.tap()
            XCTAssertTrue(wait { !later.exists })
        }
        XCTAssertTrue(wait { playback.label == "Pause" })
        playback.tap()
        XCTAssertTrue(wait { playback.label == "Play" })
        let stopped = try XCTUnwrap(output(for: surface))
        app.buttons["video-subtitle-delay"].tap()
        let settings = app.navigationBars["Subtitle Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(wait { !settings.exists && playback.label == "Play" })
        playback.tap()
        XCTAssertTrue(wait(8) {
            guard let resumed = output(for: surface) else { return false }
            return resumed.session == stopped.session && resumed.frames >= stopped.frames + 8
                && resumed.buffers >= stopped.buffers + 8
        }, "Resuming after the settings sheet must deliver both frames and sound.")
        app.buttons["video-back"].tap()
        XCTAssertTrue(wait { app.hoshiTabButton("Video").isSelected })
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.press(forDuration: 1)
        app.buttons["Remove…"].tap()
        app.buttons["Delete the copy in this app"].tap()
        XCTAssertTrue(wait { !row.exists })
        XCTAssertTrue(files.fileExists(atPath: clip.path))

        app.hoshiTabButton("Books").tap()
        XCTAssertTrue(book.waitForExistence(timeout: 8))
        book.tap()
        XCTAssertTrue(wait(10) { viewport.exists && viewport.label.contains("page=2;") })
        let image = app.descendants(matching: .any)["manga-first-image-probe"].firstMatch
        XCTAssertTrue(wait { image.exists && image.label.contains("painted_pages=1;") }, image.label)
        app.webViews.firstMatch.swipeLeft()
        XCTAssertTrue(wait { viewport.label.contains("page=1;") })
        let bubble = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "猫犬")).firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 5))
        bubble.tap()
        let copy = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Copy bubble text")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        bubble.tap()
        XCTAssertTrue(app.staticTexts["Fixture dog definition"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(surface.exists)
    }

    /// A video handed over by Files opens in the Video tab and plays, in the ordinary app and its
    /// real library. Removing it again leaves that library as it was found.
    @MainActor func testAVideoOpenedFromFilesPlaysInTheVideoTab() throws {
        continueAfterFailure = false
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("video-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_OUTPUT"] = "1"
        XCUIDevice.shared.orientation = .portrait
        let clip: URL
        let path = ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"] ?? ""
        if !path.isEmpty {
            let original = URL(fileURLWithPath: path)
            clip = folder.appendingPathComponent("Opened Clip").appendingPathExtension(original.pathExtension)
            try FileManager.default.copyItem(at: original, to: clip)
        } else {
            app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_OPEN"] = folder.path
            app.launch()
            XCTAssertTrue(app.waitForHoshiTab("Books", timeout: 30).exists, app.debugDescription)
            clip = folder.appendingPathComponent("Opened Clip.mp4")
            XCTAssertTrue(wait(60) { FileManager.default.fileExists(atPath: clip.path) })
            app.launchEnvironment.removeValue(forKey: "HOSHI_UI_TESTING_VIDEO_OPEN")
        }
        // A Files URL is its own launch. Don't leave a second automation session
        // waiting on the previous window's animations underneath the player.
        if app.state != .notRunning { app.terminate() }
        app.open(clip)
        let surface = app.otherElements["video-surface"]
        XCTAssertTrue(surface.waitForExistence(timeout: 30), "An opened video starts in the player: \(app.debugDescription)")
        func checkVideo(_ when: String) throws {
            if path.isEmpty {
                assertPictureFillsItsPlace(surface, in: app, when)
                return
            }
            // Real footage can have black borders or cuts. Require live output
            // instead of relying on the generated fixture's edge colors.
            XCTAssertTrue(wait(15) { (surface.value as? String)?.hasPrefix("Video rendered") == true })
            let start = try XCTUnwrap(output(for: surface))
            XCTAssertTrue(wait(8) {
                guard let next = output(for: surface) else { return false }
                return next.session == start.session && next.frames >= start.frames + 5
                    && next.buffers >= start.buffers + 5
            }, "Expected fresh frames and audio \(when), from \(start) to \(String(describing: surface.value))")
        }
        try checkVideo("after opening a file")
        if min(app.frame.width, app.frame.height) >= 600 {
            // Files can start the tablet in either orientation. Verify the
            // presented player and its transcription offer survive a turn.
            defer { XCUIDevice.shared.orientation = .portrait }
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(wait(10) { app.frame.width > app.frame.height && surface.exists })
            XCUIDevice.shared.orientation = .portrait
            XCTAssertTrue(wait(10) { app.frame.width < app.frame.height && surface.exists })
            try checkVideo("after rotating the opened clip")
        }
        XCTAssertTrue(wait { app.buttons["video-play-pause"].label == "Pause" }, "An opened video plays.")
        XCTAssertTrue(app.buttons["video-add-subtitles"].waitForExistence(timeout: 10), "With no subtitle file yet, the player offers to add one.")
        capture(app, "video-opened-file")
        if #available(iOS 26, *) {
            let generate = app.buttons["video-generate-subtitles"]
            XCTAssertTrue(generate.waitForExistence(timeout: 5))
            app.buttons["Not now"].tap()
            XCTAssertTrue(wait { !generate.exists && !app.buttons["video-add-subtitles"].exists },
                          "Declining must dismiss the panel and leave playback unobstructed.")
            try checkVideo("after declining transcription")
            app.buttons["video-subtitle-delay"].tap()
            XCTAssertTrue(app.buttons["video-settings-generate-subtitles"].waitForExistence(timeout: 5))
            app.buttons["Done"].tap()
        }

        app.buttons["video-back"].tap()
        XCTAssertTrue(wait { app.hoshiTabButton("Video").isSelected }, "The list behind the player is the Video tab.")
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "video-row-", "Opened Clip")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(row.label.contains("No subtitles yet"), row.label)

        row.press(forDuration: 1)
        app.buttons["Remove…"].tap()
        app.buttons["Delete the copy in this app"].tap()
        XCTAssertTrue(wait(10) { !row.exists }, "The opened video can be removed again.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: clip.path), "Removing the app's copy leaves the file that was opened.")
    }

    /// The tab is part of the ordinary app, and an empty library says how to fill it.
    @MainActor func testVideoTabOffersToAddAVideo() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launch()
        let tab = app.waitForHoshiTab("Video", timeout: 30)
        XCTAssertTrue(tab.exists, app.debugDescription)
        tab.tap()
        XCTAssertTrue(app.navigationBars["Video"].waitForExistence(timeout: 10), app.debugDescription)
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-row-"))
        if ProcessInfo.processInfo.environment["HOSHI_TEST_BUNDLED_MEDIA"] == "1" {
            let row = rows.firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertEqual(rows.count, 1)
            XCTAssertTrue(row.label.contains("Welcome to Seiun"), row.label)
            XCTAssertTrue(row.label.contains("Japanese subtitles"), row.label)
            XCTAssertFalse(app.buttons["video-play-pause"].exists)
            capture(app, "welcome-video")
            row.tap()
            let reveal = app.buttons["video-translation"]
            let surface = app.otherElements["video-surface"]
            XCTAssertTrue(reveal.waitForExistence(timeout: 30), app.debugDescription)
            XCTAssertTrue(app.webViews["current-subtitle"].waitForExistence(timeout: 10))
            XCTAssertTrue(wait(15) { (surface.value as? String)?.hasPrefix("Video rendered") == true })
            capture(app, "welcome-video-playing")
            reveal.tap()
            let done = app.buttons["video-translation-done"]
            XCTAssertTrue(done.waitForExistence(timeout: 10))
            capture(app, "welcome-video-translation")
            done.tap()
            app.buttons["video-back"].tap()
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.press(forDuration: 1)
            app.buttons["Remove…"].tap()
            app.buttons["Delete the copy in this app"].tap()
            XCTAssertTrue(row.waitForNonExistence(timeout: 10))
            app.terminate()
            app.launch()
            app.waitForHoshiTab("Video").tap()
            XCTAssertFalse(row.waitForExistence(timeout: 2))
        } else {
            try XCTSkipIf(rows.firstMatch.waitForExistence(timeout: 2), "Check empty libraries on a fresh install without the intro.")
        }
        XCTAssertTrue(app.buttons["video-add"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["video-add-external"].exists)
        capture(app, "video-empty")
        // A folded phone can move the trailing toolbar into the system More menu.
        func chooseToolbarItem(_ identifier: String, label: String) {
            let item = app.buttons[identifier].firstMatch
            if item.exists && item.isHittable { item.tap(); return }
            let overflow = app.buttons["BottomOverflowBarButtonItem"].firstMatch
            XCTAssertTrue(overflow.waitForExistence(timeout: 5), app.debugDescription)
            overflow.tap()
            let choice = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", identifier, label)).firstMatch
            XCTAssertTrue(choice.waitForExistence(timeout: 5), app.debugDescription)
            choice.tap()
        }
        chooseToolbarItem("video-book-sync", label: "Book Sync")
        XCTAssertTrue(app.navigationBars["Book Sync"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Connect private library"].waitForExistence(timeout: 5)
                      || app.buttons["Refresh"].exists, app.debugDescription)
        let positions = app.buttons["video-icloud-positions-settings"].firstMatch
        XCTAssertTrue(positions.waitForExistence(timeout: 5))
        positions.tap()
        let toggle = app.switches["video-icloud-positions"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertTrue(toggle.isEnabled)
        XCTAssertEqual(toggle.value as? String, "0")
        app.navigationBars["Playback positions"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Book Sync"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Book Sync"].waitForNonExistence(timeout: 5))
        chooseToolbarItem("video-add-menu", label: "Add")
        XCTAssertTrue(app.buttons["Add a folder…"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Play from a drive…"].exists)
        capture(app, "video-add-menu")
    }

    /// WebKit can expose several nested accessibility nodes for a single subtitle.
    /// Measure the loaded caption first, then require a separate card containing the tapped word.
    @discardableResult
    @MainActor private func openClipDictionary(in app: XCUIApplication, startingWith initial: String = "本",
                                               file: StaticString = #filePath, line: UInt = #line) -> Int {
        let caption = app.webViews["current-subtitle"]
        let prefix = NSPredicate(format: "label BEGINSWITH %@", initial)
        let word = caption.staticTexts.matching(prefix).firstMatch
        XCTAssertTrue(word.waitForExistence(timeout: 10), app.debugDescription, file: file, line: line)
        let baseline = app.webViews.count
        let captionFrame = caption.frame
        // Ruby and following kana can share an accessibility element. Tap the first base glyph.
        let frame = word.frame
        let x = min(0.25, frame.height * 0.25 / max(1, frame.width))
        word.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.75)).tap()
        XCTAssertTrue(wait(10) {
            guard app.otherElements["video-dismiss-popup"].exists, app.buttons["video-play-pause"].label == "Play",
                  app.webViews.count > baseline else { return false }
            return app.webViews.allElementsBoundByIndex.contains { web in
                let frame = web.frame
                return !frame.isEmpty && frame.maxY <= captionFrame.minY + 1
                    && web.staticTexts.matching(prefix).firstMatch.exists
            }
        }, "Tapping \(initial) must pause the video and show its dictionary entry above the subtitle",
            file: file, line: line)
        return baseline
    }

    @MainActor private func assertDictionaryClosed(in app: XCUIApplication, baseline: Int, playing: Bool,
                                                   _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let play = app.buttons["video-play-pause"]
        let dismiss = app.otherElements["video-dismiss-popup"]
        let caption = app.webViews["current-subtitle"]
        XCTAssertTrue(wait(10) {
            !dismiss.exists && caption.exists && app.webViews.count == baseline
                && play.label == (playing ? "Pause" : "Play")
        }, "\(message). Expected \(baseline) web views, found \(app.webViews.count). Transport \(play.label).",
            file: file, line: line)
    }

    @MainActor private func output(for surface: XCUIElement) -> (frames: Int, buffers: Int, session: UUID)? {
        guard let status = surface.value as? String else { return nil }
        let fields = status.split(separator: " ")
        func value(_ prefix: String) -> String? {
            fields.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
        guard let frames = value("displayed:").flatMap(Int.init),
              let buffers = value("played:").flatMap(Int.init),
              let session = value("session:").flatMap(UUID.init(uuidString:)) else { return nil }
        return (frames, buffers, session)
    }

    /// VideoTestClip brightens from 110 to 239 over a minute. Sample only the middle half of
    /// the picture in both axes so rotation, subtitles and transport animations cannot fake motion.
    @MainActor private func clipBrightness(_ surface: XCUIElement) -> Int? {
        guard surface.exists, (surface.value as? String)?.hasPrefix("Video rendered") == true,
              let image = surface.screenshot().image.cgImage else { return nil }
        var samples = [UInt8](repeating: 0, count: 25)
        let drawn = samples.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 5, height: 5, bitsPerComponent: 8,
                                          bytesPerRow: 5, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: -2.5, y: -2.5, width: 10, height: 10))
            return true
        }
        guard drawn else { return nil }
        let median = Int(samples.sorted()[12])
        return median > 60 ? median : nil
    }

    /// A moving scrubber and a VLC "playing" state can both accompany a frozen picture.
    /// Require two separate increases, so a single delayed frame cannot pass the check.
    @MainActor private func assertClipAdvances(_ surface: XCUIElement, in app: XCUIApplication, frame: CGRect,
                                              _ when: String, file: StaticString = #filePath, line: UInt = #line) {
        let clock = app.staticTexts["video-time"]
        let start = clock.exists ? clock.label : nil
        var levels: [Int] = []
        let advanced = wait(10) {
            guard let level = clipBrightness(surface) else { return false }
            if levels.isEmpty || level >= (levels.last ?? 0) + 2 { levels.append(level) }
            return levels.count >= 3 && (start == nil || clock.label != start)
        }
        if !advanced { capture(app, "video-stalled-\(when)") }
        XCTAssertTrue(advanced, "Picture did not advance \(when). Grey levels \(levels), \(String(describing: surface.value))",
                      file: file, line: line)
        assertSamePictureFrame(surface, frame, when, file: file, line: line)
    }

    @MainActor private func assertSamePictureFrame(_ surface: XCUIElement, _ frame: CGRect, _ when: String,
                                                  file: StaticString = #filePath, line: UInt = #line) {
        let current = surface.frame
        XCTAssertTrue(frame.insetBy(dx: -2, dy: -2).contains(current) && current.insetBy(dx: -2, dy: -2).contains(frame),
                      "Picture moved \(when) from \(frame) to \(current)", file: file, line: line)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}

// The same pixel check applies when a hinge changes the available screen mid-session.
extension XCTestCase {
    @MainActor fileprivate func wait(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }

    /// The clip is plain grey on a black player. Look at the pixels: VLC can report a picture
    /// while nothing reaches the screen, or draw it at another size than the layout believes.
    @MainActor func assertPictureFillsItsPlace(_ surface: XCUIElement, in app: XCUIApplication, _ when: String,
                                                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(wait(30) { (surface.value as? String)?.hasPrefix("Video rendered") == true },
                      "VLC never drew a frame \(when): \(String(describing: surface.value))", file: file, line: line)
        var seen = "no screenshot"
        XCTAssertTrue(wait(10) {
            let frame = surface.frame
            guard let lit = litArea(around: frame, in: app) else { return false }
            seen = "lit \(lit), surface \(frame), \(String(describing: surface.value))"
            return abs(lit.minX - frame.minX) < 2 && abs(lit.maxX - frame.maxX) < 2
                && abs(lit.minY - frame.minY) < 2 && abs(lit.maxY - frame.maxY) < 2
        }, "The picture does not fill its place on screen \(when): \(seen)", file: file, line: line)
        XCTAssertEqual(surface.frame.width / surface.frame.height, 16.0 / 9.0, accuracy: 0.02, "The clip keeps its shape \(when).", file: file, line: line)
    }

    /// The lit rectangle on screen, in points, found along the row and the column through the
    /// middle of `frame`. Everything around the picture is black.
    @MainActor private func litArea(around frame: CGRect, in app: XCUIApplication) -> CGRect? {
        let window = app.windows.firstMatch
        let bounds = window.frame, shot = window.screenshot().image
        guard bounds.width > 0, frame.width > 1, frame.height > 1, shot.size.width > 0 else { return nil }
        // A screenshot of a turned device carries its turn as metadata. Redraw it the way it is seen.
        let format = UIGraphicsImageRendererFormat()
        format.scale = shot.scale; format.opaque = true
        let seenImage = UIGraphicsImageRenderer(size: shot.size, format: format).image { _ in shot.draw(in: CGRect(origin: .zero, size: shot.size)) }
        guard let image = seenImage.cgImage else { return nil }
        let scale = CGFloat(image.width) / bounds.width
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { return nil }
        func lit(_ x: Int, _ y: Int) -> Bool {
            let offset = (y * image.width + x) * 4
            return max(pixels[offset], pixels[offset + 1], pixels[offset + 2]) > 60
        }
        let local = frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        let row = min(image.height - 1, max(0, Int(local.midY * scale)))
        // Sample the vertical extent away from the centered subtitle pill (and corner badges).
        let sampleX = local.width >= 200 ? (local.minX + local.width * 0.15) : local.midX
        let column = min(image.width - 1, max(0, Int(sampleX * scale)))
        // Stay near the picture: the header above and the scrubber just below are lit too.
        let top = max(0, Int((local.minY - 2) * scale)), bottom = min(image.height, Int((local.maxY + 2) * scale))
        guard top < bottom else { return nil }
        let columns = (0..<image.width).filter { lit($0, row) }, rows = (top..<bottom).filter { lit(column, $0) }
        guard let left = columns.first, let right = columns.last, let first = rows.first, let last = rows.last else { return nil }
        return CGRect(x: bounds.minX + CGFloat(left) / scale, y: bounds.minY + CGFloat(first) / scale,
                      width: CGFloat(right - left + 1) / scale, height: CGFloat(last - first + 1) / scale)
    }
}

extension VideoPlayerUITests {
    @MainActor func testShowEpisodeSwipeMarksWatchedUnwatchedAndConfirmsRemoval() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_SHOW"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_SECONDS"] = "6"
        app.launch()
        let show = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-local-show-")).firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: 30))
        show.tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-row-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(row.label.contains("Watched"))
        row.swipeRight()
        let mark = app.buttons["Mark as watched"].firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 5))
        XCTAssertFalse(row.label.contains("Watched"), "A swipe alone must never discard the resume point")
        mark.tap()
        XCTAssertTrue(wait(10) { row.label.contains("Watched") && row.isEnabled }, row.label)
        XCTAssertFalse(app.otherElements["video-surface"].exists)
        row.swipeLeft()
        let undo = app.buttons["Mark as unwatched"].firstMatch
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        undo.tap()
        XCTAssertTrue(wait { !row.label.contains("Watched") && row.label.contains("0:00 / 0:06") }, row.label)
        row.swipeLeft()
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        let confirmation = app.buttons["Delete the copy in this app"].firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists { cancel.tap() }
        else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.9)).tap() }
        XCTAssertTrue(wait { !confirmation.exists && row.isHittable })
        #else
        throw XCTSkip("Episode swipe tests use an isolated simulator library.")
        #endif
    }
}
