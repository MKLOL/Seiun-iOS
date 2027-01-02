import XCTest

final class PodcastTranscriptUITests: XCTestCase {
    @MainActor func testReaderAppearanceIsAvailableInsideTranscript() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING_PODCAST"] = "1"
        app.launch()
        let appearance = app.buttons["podcast-appearance"]
        XCTAssertTrue(appearance.waitForExistence(timeout: 15))
        capture(app, "podcast-furigana-visible")
        appearance.tap()
        let hide = app.switches["Hide Furigana"]
        XCTAssertTrue(hide.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Text Orientation"].exists)
        XCTAssertFalse(app.staticTexts["Paginated"].exists)
        let initial = try XCTUnwrap(hide.value as? String, hide.debugDescription)
        XCTAssertTrue(["0", "1"].contains(initial), hide.debugDescription)
        // SwiftUI exposes the whole labeled row as the switch. Tap the visible trailing
        // control; a center tap lands in empty space between its label and the knob.
        func toggle() {
            hide.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: hide.frame.width - min(26, hide.frame.width / 2), dy: hide.frame.height / 2)).tap()
        }
        toggle()
        XCTAssertTrue(wait { hide.value as? String != initial })
        toggle()
        XCTAssertTrue(wait { hide.value as? String == initial })
        app.buttons["close-reader-settings"].tap()
        XCTAssertTrue(appearance.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["podcast-play-pause"].label, "Play")
    }

    @MainActor func testTimestampPlaybackWordLookupEnglishAndFollowing() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING_PODCAST"] = "1"
        app.launch()
        XCUIDevice.shared.orientation = .portrait
        let transcript = app.webViews["podcast-transcript-lines"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 15), app.debugDescription)
        let timestamp = transcript.buttons["Play from 0m 10s"]
        XCTAssertTrue(timestamp.waitForExistence(timeout: 15), app.debugDescription)
        let player = app.buttons["podcast-play-pause"]
        XCTAssertEqual(player.label, "Play", "Opening a transcript must be quiet.")
        XCTAssertFalse(app.staticTexts["I read books. I study Japanese."].firstMatch.exists)
        app.buttons["podcast-toggle-english"].tap()
        XCTAssertTrue(app.staticTexts["I read books. I study Japanese."].firstMatch.waitForExistence(timeout: 5))
        app.buttons["podcast-toggle-english"].tap()
        timestamp.tap()
        XCTAssertTrue(wait { player.label == "Pause" })
        tapFixtureWord(in: app, transcript: transcript, player: player)
        capture(app, "podcast-word-lookup-pauses-original")
        // A full-width dictionary leaves no usable side margin. Start and end the
        // drag in the larger visible section of the transcript, above or below it.
        let viewport = transcript.frame
        let card = try dictionaryFrame(in: app, excluding: viewport)
        let above = max(0, card.minY - viewport.minY)
        let below = max(0, viewport.maxY - card.maxY)
        let height = min(viewport.height, max(above, below))
        XCTAssertGreaterThan(height, 60, "A lookup must leave room to scroll the transcript.")
        let top = above >= below ? 0 : viewport.height - height
        let origin = transcript.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: viewport.width / 2, dy: top + height * 0.8)).press(forDuration: 0.1,
            thenDragTo: origin.withOffset(CGVector(dx: viewport.width / 2, dy: top + height * 0.2)))
        let follow = app.buttons["Follow playback"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5))
        XCTAssertEqual(player.label, "Play", "Manual scrolling must leave playback paused.")
        follow.tap()
        XCTAssertTrue(wait { !follow.exists })
        XCTAssertEqual(player.label, "Play", "Reading away from the active line must not resume audio.")
        capture(app, "podcast-following-transcript")
    }

    /// Use the synthetic original recording and transcript, never a personal podcast.
    @MainActor func testPodcastStatisticsTrackTranscriptStudyAndShareReadingLayout() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING_PODCAST"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let transcript = app.webViews["podcast-transcript-lines"]
        let timestamp = transcript.buttons["Play from 0m 10s"]
        XCTAssertTrue(timestamp.waitForExistence(timeout: 15))
        let player = app.buttons["podcast-play-pause"]
        XCTAssertEqual(player.label, "Play")
        timestamp.tap()
        XCTAssertTrue(wait { player.label == "Pause" })
        // Wait for actual playback. The transcript timestamps are all multiples of ten.
        let advanced = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "0m 1[2-7]s")).firstMatch
        XCTAssertTrue(advanced.waitForExistence(timeout: 6))
        tapFixtureWord(in: app, transcript: transcript, player: player)
        app.buttons["podcast-toggle-english"].tap()
        XCTAssertTrue(app.staticTexts["I read books. I study Japanese."].firstMatch.waitForExistence(timeout: 5))
        let statistics = app.buttons["podcast-statistics"]
        XCTAssertTrue(statistics.waitForExistence(timeout: 5))
        statistics.tap()
        let screen = MediaStatisticsScreen(app: app, medium: .podcast)
        screen.verifyOverviewAndTrends(capture: capture)
        screen.openEpisode(current: true, titled: "Podcast transcript")
        let total = try screen.seconds("elapsed")
        let playing = try screen.seconds("playing")
        let paused = try screen.seconds("paused")
        XCTAssertGreaterThan(playing, 0)
        XCTAssertLessThan(playing, 10, "Jumping to the second line must not earn ten seconds of listening")
        XCTAssertGreaterThan(paused, 0)
        XCTAssertLessThanOrEqual(abs(total - playing - paused), 1)
        XCTAssertEqual(try screen.value("pauses"), "1")
        XCTAssertEqual(try screen.value("word-taps"), "1")
        XCTAssertEqual(try screen.value("lookups"), "1")
        XCTAssertEqual(try screen.value("translations"), "1")
        XCTAssertEqual(try screen.value("cues"), "1", "The line playing after the timestamp jump was heard once")
        XCTAssertEqual(try screen.value("seeks"), "1")
        screen.done.tap()
        XCTAssertTrue(wait { statistics.isHittable && player.label == "Play" },
                      "Dismissing statistics must preserve the transcript pause")
    }

    // One four-minute silent WAV, a WebKit transcript and an offline dictionary.
    // Keep the same player alive across all the menus in each test.
    @MainActor private func startTranscriptJourney(fullWidth: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING_PODCAST"] = "1"
        if fullWidth {
            app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
            app.launchArguments += ["-popupFullWidth", "<true/>", "-dictionaryCardStyle", "none",
                                    "-readerHideFurigana", "<false/>", "-audioEnableAutoplay", "<false/>"]
        }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        XCTAssertTrue(app.webViews["podcast-transcript-lines"].buttons["Play from 0m 10s"].waitForExistence(timeout: 15))
        XCTAssertTrue(wait { app.buttons["podcast-play-pause"].isHittable })
        XCTAssertEqual(app.buttons["podcast-play-pause"].label, "Play")
        return app
    }

    @MainActor func testSessionPodcastFullWidthDictionaryKeepsPlaybackControlsReachable() throws {
        let app = startTranscriptJourney(fullWidth: true)
        let transcript = app.webViews["podcast-transcript-lines"]
        let player = app.buttons["podcast-play-pause"]
        let slider = app.sliders["Playback position"]
        transcript.buttons["Play from 0m 10s"].tap()
        XCTAssertTrue(wait { player.label == "Pause" })
        tapFixtureWord(in: app, transcript: transcript, player: player)

        let viewport = transcript.frame
        let frame = try dictionaryFrame(in: app, excluding: viewport)
        let expectedWidth = viewport.width >= 600 ? min(600, viewport.width - 12) : viewport.width - 12
        XCTAssertEqual(frame.width, expectedWidth, accuracy: 2, "Exercise the actual full-width setting")
        XCTAssertTrue(slider.exists)
        XCTAssertLessThanOrEqual(frame.maxY, slider.frame.minY, "The dictionary must leave the scrubber exposed")
        XCTAssertTrue(slider.isHittable && player.isHittable)
        // Tap Play directly, without dismissing the card or letting XCTest scroll.
        let center = CGVector(dx: 0.5, dy: 0.5)
        player.coordinate(withNormalizedOffset: center).tap()
        XCTAssertTrue(wait { player.label == "Pause" })
        player.coordinate(withNormalizedOffset: center).tap()
        XCTAssertTrue(wait { player.label == "Play" })
    }

    @MainActor func testJourneyPodcastTransportAcrossSpeedAppearanceAndRotation() throws {
        let app = startTranscriptJourney()
        defer { XCUIDevice.shared.orientation = .portrait }
        let player = app.buttons["podcast-play-pause"]
        let speed = app.buttons["Playback speed"].firstMatch
        let appearance = app.buttons["podcast-appearance"]
        let forward = app.buttons["Forward 15 seconds"]
        let back = app.buttons["Back 15 seconds"]
        func chooseSpeed(_ label: String) {
            XCTAssertTrue(wait { speed.isHittable && speed.isEnabled })
            speed.tap()
            let choice = app.buttons[label].firstMatch
            XCTAssertTrue(choice.waitForExistence(timeout: 4), app.debugDescription)
            choice.tap()
            XCTAssertTrue(wait { !choice.exists && player.isHittable })
        }

        // A visible Play button can belong to an unprepared player. Require
        // the recording duration and check both the clock and the scrubber.
        XCTAssertTrue(app.staticTexts["4m 0s"].waitForExistence(timeout: 6), app.debugDescription)
        let slider = app.sliders["Playback position"].firstMatch
        func seconds() -> Double { Double(slider.normalizedSliderPosition) * 240 }
        XCTAssertTrue(wait { slider.exists && seconds() == 0 }, app.debugDescription)
        let freeRotation = min(app.frame.width, app.frame.height) >= 600
        for (index, orientation) in [UIDeviceOrientation.portrait, .landscapeLeft, .portrait].enumerated() {
            XCUIDevice.shared.orientation = orientation
            let landscape = freeRotation && orientation.isLandscape
            XCTAssertTrue(wait { (app.frame.width > app.frame.height) == landscape })
            XCTAssertTrue(wait { forward.isHittable && back.isHittable && player.isHittable })
            XCTAssertFalse(speed.frame.intersects(forward.frame), "Speed and skip must have distinct touch targets")
            forward.tap()
            XCTAssertTrue(wait { abs(seconds() - 15) <= 1.3 && app.staticTexts["0m 15s"].exists }, app.debugDescription)
            chooseSpeed(index == 1 ? "1×" : "2×")
            XCTAssertTrue(wait { appearance.isHittable })
            appearance.tap()
            let close = app.buttons["close-reader-settings"]
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            close.tap()
            XCTAssertTrue(wait { back.isHittable && player.label == "Play" && abs(seconds() - 15) <= 1.3 })
            back.tap()
            XCTAssertTrue(wait { seconds() == 0 }, app.debugDescription)
        }

        // Measure actual speed against elapsed wall time. A 1× player cannot
        // gain 35% over an eight-second interval, even on a rounded slider.
        let started = ProcessInfo.processInfo.systemUptime
        player.tap()
        XCTAssertTrue(wait { player.label == "Pause" })
        RunLoop.current.run(until: Date().addingTimeInterval(8))
        let advanced = seconds()
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertGreaterThan(advanced, elapsed * 1.35, "The 2× menu choice must advance playback faster than real time")
        chooseSpeed("1×")
        XCTAssertEqual(player.label, "Pause", "Changing rate during playback must not pause it")
        player.tap()
        XCTAssertTrue(wait { player.label == "Play" && speed.isHittable })
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    @MainActor func testJourneyPodcastLookupAndCancelHistoryAcrossRepeatedSheets() throws {
        let app = startTranscriptJourney()
        let player = app.buttons["podcast-play-pause"]
        let transcript = app.webViews["podcast-transcript-lines"]
        let english = app.buttons["podcast-toggle-english"]
        let stats = app.buttons["podcast-statistics"]
        let screen = MediaStatisticsScreen(app: app, medium: .podcast)
        let translation = app.staticTexts["I read books. I study Japanese."].firstMatch
        transcript.buttons["Play from 0m 10s"].tap()
        XCTAssertTrue(wait { player.label == "Pause" })
        tapFixtureWord(in: app, transcript: transcript, player: player)
        english.tap()
        XCTAssertTrue(translation.waitForExistence(timeout: 5))
        XCTAssertEqual(english.label, "Hide English")
        stats.tap()
        screen.showEpisodes()
        let options = app.buttons["podcast-episode-history-options"]
        XCTAssertTrue(wait { options.exists && options.isEnabled && options.isHittable })
        options.tap()
        let clear = app.buttons["podcast-episode-clear"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        if !clear.isHittable { app.swipeUp() }
        XCTAssertTrue(clear.isHittable)
        clear.tap()
        let destructive = app.buttons["Clear history"].firstMatch
        XCTAssertTrue(destructive.waitForExistence(timeout: 5))
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists { cancel.tap() }
        else {
            // Regular-width confirmation popovers dismiss when tapped outside.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.1)).tap()
        }
        XCTAssertTrue(wait { !destructive.exists && clear.isHittable && screen.done.isHittable })
        screen.done.tap()
        XCTAssertTrue(wait { stats.isHittable && player.label == "Play" && translation.exists })
        english.tap()
        XCTAssertTrue(translation.waitForNonExistence(timeout: 5))
        stats.tap()
        screen.openEpisode(current: true, titled: "Podcast transcript")
        let taps = try screen.value("word-taps")
        XCTAssertGreaterThan(try XCTUnwrap(Int(taps)), 0, "Cancel must preserve the lookup")
        screen.done.tap()
        XCTAssertTrue(wait { player.isHittable && player.label == "Play" && english.label == "Show English" })
        player.tap()
        XCTAssertTrue(wait { player.label == "Pause" })
        player.tap()
        XCTAssertTrue(wait { player.label == "Play" && stats.isHittable })
    }

    @MainActor func testMissingPodcastRecordingKeepsTranscriptWithoutUnrelatedControls() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING_PODCAST"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_PODCAST_MISSING_AUDIO"] = "1"
        app.launch()
        let transcript = app.webViews["podcast-transcript-lines"]
        let timestamp = transcript.buttons["Play from 0m 10s"]
        let restore = app.buttons["Restore test recording"]
        let missing = app.staticTexts["This recording is no longer on the device. Add it again."]
        let player = app.buttons["podcast-play-pause"]
        func assertOtherStillPlaying() {
            XCTAssertTrue(wait { restore.value as? String == "Other playing" }, app.debugDescription)
            XCTAssertTrue(missing.exists)
            XCTAssertFalse(player.exists)
            XCTAssertFalse(app.sliders["Playback position"].exists)
            XCTAssertFalse(app.buttons["Forward 15 seconds"].exists)
        }
        XCTAssertTrue(timestamp.waitForExistence(timeout: 15))
        assertOtherStillPlaying()
        timestamp.tap()
        assertOtherStillPlaying()
        tapFixtureWord(in: app, transcript: transcript, player: nil)
        assertOtherStillPlaying()
        app.buttons["podcast-toggle-english"].tap()
        XCTAssertTrue(app.staticTexts["I read books. I study Japanese."].firstMatch.waitForExistence(timeout: 5))
        assertOtherStillPlaying()
        restore.tap()
        timestamp.tap()
        XCTAssertTrue(wait { player.exists && player.label == "Pause" && !missing.exists }, app.debugDescription)
        XCTAssertTrue(app.staticTexts["4m 0s"].exists)
        player.tap()
        XCTAssertTrue(wait { player.label == "Play" })
        XCTAssertGreaterThan(app.sliders["Playback position"].normalizedSliderPosition, 0.03)
    }

    @MainActor private func dictionaryFrame(in app: XCUIApplication, excluding viewport: CGRect) throws -> CGRect {
        let card = try XCTUnwrap(app.webViews.allElementsBoundByIndex.first {
            $0.frame != viewport && $0.staticTexts["本"].firstMatch.exists
        })
        return card.frame
    }

    @MainActor private func tapFixtureWord(in app: XCUIApplication, transcript: XCUIElement, player: XCUIElement?) {
        let sentence = transcript.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "本")).firstMatch
        XCTAssertTrue(sentence.waitForExistence(timeout: 5))
        // WebKit exposes the ruby plus following kana as one accessibility text element
        // ("本ほんを"). Its upper third is the reading; the lower left is the 本 base glyph.
        sentence.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.75)).tap()
        if let player { XCTAssertTrue(wait { player.label == "Play" }, "A word tap must pause audio.") }
        // A WKWebView exposes nested WebViews without identifiers. Exclude the entire
        // transcript viewport, not just its named outer node, when checking the dictionary card.
        XCTAssertTrue(wait {
            app.webViews.allElementsBoundByIndex.contains { web in
                web.frame != transcript.frame && web.staticTexts["本"].firstMatch.exists
            }
        }, app.debugDescription)
    }

    private func wait(_ predicate: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(5)
        while !predicate(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        return predicate()
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
}

#if targetEnvironment(simulator)
/// Use a disposable simulator. The two Files tests also need "Seiun Tests" under On My iPad.
final class PodcastFilesUITests: XCTestCase {
    @MainActor private func launchLibrary(requiresFiles: Bool = true) throws -> XCUIApplication {
        if requiresFiles { try XCTSkipUnless(ProcessInfo.processInfo.environment["SEIUN_PODCAST_FILES"] == "1") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_DEVICE_ACCEPTANCE"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        XCTAssertTrue(app.staticTexts["Welcome to Seiun"].firstMatch.waitForExistence(timeout: 20))
        return app
    }

    /// Device acceptance launches an isolated local library containing a new
    /// temporary copy of the welcome audio. Never play, share or delete it.
    @MainActor func testJourneyPodcastRenameSaveAndCancelledDeletion() throws {
        let app = try launchLibrary(requiresFiles: false)
        XCTAssertTrue(app.navigationBars["Seiun device test"].exists)
        let more = app.buttons.matching(identifier: "local-podcast-more")
        XCTAssertEqual(more.count, 1)
        let rename = app.alerts["Rename recording"]
        let field = rename.textFields.firstMatch
        func openRename() {
            more.element.tap()
            let action = app.buttons["Rename"].firstMatch
            XCTAssertTrue(action.waitForExistence(timeout: 5))
            action.tap()
            XCTAssertTrue(field.waitForExistence(timeout: 5))
        }
        openRename()
        field.tap()
        field.typeText("42")
        let changed = try XCTUnwrap(field.value as? String)
        XCTAssertTrue(changed.contains("42"))
        rename.buttons["Save"].tap()
        let title = app.staticTexts[changed].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "Saving must update the visible recording")
        more.element.tap()
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        let prompt = app.alerts["Delete this recording and its transcript?"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        prompt.buttons["Cancel"].tap()
        XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))
        XCTAssertTrue(title.exists)
        XCTAssertEqual(more.count, 1)
        openRename()
        XCTAssertEqual(field.value as? String, changed)
        field.tap()
        field.typeText("73")
        rename.buttons["Cancel"].tap()
        XCTAssertTrue(rename.waitForNonExistence(timeout: 5))
        XCTAssertTrue(title.exists)
        XCTAssertTrue(more.element.isHittable)
    }

    @MainActor private func file(_ name: String, in app: XCUIApplication) -> XCUIElement {
        func cell(_ label: String) -> XCUIElement {
            app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
        }
        let result = cell(name)
        if !result.waitForExistence(timeout: 1) {
            if !cell("Seiun Tests").exists {
                if !cell("On My iPad").exists, app.buttons["Browse"].exists { app.buttons["Browse"].tap() }
                XCTAssertTrue(cell("On My iPad").waitForExistence(timeout: 4))
                cell("On My iPad").tap()
            }
            XCTAssertTrue(cell("Seiun Tests").waitForExistence(timeout: 5))
            cell("Seiun Tests").tap()
        }
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        return result
    }

    @MainActor func testAttachToExistingRecording() throws {
        let app = try launchLibrary()
        app.buttons["local-podcast-import-transcript"].firstMatch.tap()
        file("02 River, vtt", in: app).tap()
        let read = app.buttons["local-podcast-read-along"].firstMatch
        XCTAssertTrue(read.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        read.tap()
        XCTAssertTrue(app.webViews["podcast-transcript-lines"].buttons["Play from 0m 0s"].waitForExistence(timeout: 8))
    }

    @MainActor func testImportFromFilesAndReplace() throws {
        let app = try launchLibrary()
        app.buttons["local-podcast-add"].tap()
        file("01 Sky, wav", in: app).tap()
        app.cells["01 Sky, srt"].tap()
        let open = app.buttons["Open"]
        XCTAssertTrue(app.cells["01 Sky, wav"].isSelected && app.cells["01 Sky, srt"].isSelected)
        XCTAssertTrue(open.isEnabled)
        XCTAssertTrue(app.buttons["Deselect All"].waitForExistence(timeout: 3))
        open.tap()
        if !open.waitForNonExistence(timeout: 3) {
            app.typeKey(XCUIKeyboardKey.enter.rawValue, modifierFlags: [])
        }
        XCTAssertTrue(open.waitForNonExistence(timeout: 6), app.debugDescription)
        let read = app.buttons["local-podcast-read-along"].firstMatch
        XCTAssertTrue(read.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        read.tap()
        let text = app.webViews["podcast-transcript-lines"]
        XCTAssertTrue(text.buttons["Play from 0m 7s"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["podcast-toggle-english"].exists)
        app.buttons["Close"].tap()

        func replace(_ name: String) {
            app.buttons.matching(identifier: "local-podcast-more").firstMatch.tap()
            app.buttons["local-podcast-import-transcript"].firstMatch.tap()
            file(name, in: app).tap()
        }
        replace("05 Invalid")
        XCTAssertTrue(app.alerts["Couldn’t import files"].waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["OK"].tap()
        replace("04 Replace")
        let alert = app.alerts["Replace this transcript?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), app.debugDescription)
        alert.buttons["Cancel"].tap()
        read.tap()
        XCTAssertTrue(text.buttons["Play from 0m 7s"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["podcast-toggle-english"].exists)
        app.buttons["Close"].tap()
        replace("04 Replace")
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Replace"].tap()
        read.tap()
        let english = app.buttons["podcast-toggle-english"]
        XCTAssertTrue(english.waitForExistence(timeout: 5))
        if english.label == "Show English" { english.tap() }
        XCTAssertTrue(app.staticTexts["It is sunny today."].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Close"].tap()
    }
}
#endif
