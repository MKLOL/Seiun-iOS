import XCTest
import UIKit

final class VideoPlayerUITests: XCTestCase {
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
        let word = subtitle.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "本")).firstMatch
        XCTAssertTrue(word.waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "video-playing")
        // WebKit exposes the ruby and its base as one text element; the lower part is the base glyph.
        word.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.75)).tap()
        XCTAssertTrue(wait { play.label == "Play" }, "A word tap pauses the video.")
        XCTAssertTrue(wait(10) { app.webViews.count > 1 }, "The dictionary card is a second web view: \(app.debugDescription)")
        capture(app, "video-dictionary")

        let dismiss = app.otherElements["video-dismiss-popup"]
        dismiss.tap()
        XCTAssertTrue(wait { play.label == "Pause" }, "Closing the card resumes a video that was playing.")
        XCTAssertTrue(wait { !dismiss.exists }, "The lookup is over: the picture takes taps for play and pause again.")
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
        XCTAssertTrue(wait { abs(subtitle.frame.midY - reveal.frame.midY) < 3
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
        play.tap()
        XCTAssertTrue(wait { play.label == "Play" })
        XCTAssertFalse(english.exists, "Pausing the player must not reveal the translation")
        let controls = app.buttons["video-toggle-controls"]
        controls.tap()
        XCTAssertTrue(wait { !play.isHittable && reveal.isHittable && abs(subtitle.frame.midY - reveal.frame.midY) < 3 })
        reveal.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(wait { controls.isHittable })
        controls.tap()
        // XCTest can cache the transport's hidden hit target after expanding the picture.
        XCTAssertTrue(wait { play.label == "Play" && app.frame.contains(play.frame) }, "Paused playback must stay paused")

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
        let word = app.webViews["current-subtitle"].staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "本")).firstMatch
        let dismiss = app.otherElements["video-dismiss-popup"]
        XCTAssertTrue(translate.waitForExistence(timeout: 60))
        app.buttons["Forward 10 seconds"].tap()
        XCTAssertTrue(wait { play.label == "Pause" && translate.isHittable }, "Seeking normally preserves play")
        let seeks: [() -> Void] = [
            { app.buttons["Forward 10 seconds"].tap() },
            { app.buttons["Back 10 seconds"].tap() },
            { app.sliders["Video position"].adjust(toNormalizedSliderPosition: 0.4) },
            { app.buttons["Previous subtitle"].tap() }
        ]
        for seek in seeks {
            XCTAssertTrue(word.waitForExistence(timeout: 5))
            word.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.75)).tap()
            XCTAssertTrue(wait { dismiss.exists && play.label == "Play" })
            seek()
            XCTAssertTrue(wait { !dismiss.exists && play.label == "Play" && translate.isHittable },
                          "A seek within the same subtitle clears the lookup without resuming")
        }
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
        let first = app.staticTexts["I read a book."]
        let second = app.staticTexts["I study Japanese in the school library."]
        XCTAssertFalse(first.exists || second.exists)
        capture(app, "video-overlap-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait { app.frame.width > app.frame.height && button.isHittable })
        let longLine = captions.element(boundBy: 1)
        XCTAssertTrue(wait { button.frame.minX >= longLine.frame.maxX
            && app.frame.contains(button.frame) && button.frame.minY > captions.firstMatch.frame.minY })
        capture(app, "video-overlap-landscape")
        button.tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5) && second.waitForExistence(timeout: 5))
        app.buttons["video-translation-done"].tap()
        XCTAssertTrue(wait { button.isHittable && !first.exists && !second.exists })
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

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait { app.frame.width > app.frame.height }, "The player turns with the device.")
        XCTAssertTrue(wait { surface.frame.width > upright.width + 1 }, "A wider screen gives a larger picture: \(surface.frame)")
        assertPictureFillsItsPlace(surface, in: app, "on its side")
        XCTAssertTrue(app.webViews["current-subtitle"].waitForExistence(timeout: 10), "Subtitles stay on screen: \(app.debugDescription)")
        capture(app, "video-landscape")
        let play = app.buttons["video-play-pause"]
        if !play.isHittable {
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

    /// A video handed over by Files opens in the Video tab and plays, in the ordinary app and its
    /// real library. Removing it again leaves that library as it was found.
    @MainActor func testAVideoOpenedFromFilesPlaysInTheVideoTab() throws {
        continueAfterFailure = false
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("video-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_OPEN"] = folder.path
        app.launch()
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.waitForHoshiTab("Books", timeout: 30).exists, app.debugDescription)
        let clip = folder.appendingPathComponent("Opened Clip.mp4")
        XCTAssertTrue(wait(60) { FileManager.default.fileExists(atPath: clip.path) }, "The app writes the clip this test opens.")

        app.open(clip)
        let surface = app.otherElements["video-surface"]
        XCTAssertTrue(surface.waitForExistence(timeout: 30), "An opened video starts in the player: \(app.debugDescription)")
        assertPictureFillsItsPlace(surface, in: app, "after opening a file")
        XCTAssertTrue(wait { app.buttons["video-play-pause"].label == "Pause" }, "An opened video plays.")
        XCTAssertTrue(app.buttons["video-add-subtitles"].waitForExistence(timeout: 10), "With no subtitle file yet, the player offers to add one.")
        capture(app, "video-opened-file")
        if #available(iOS 26, *) {
            let generate = app.buttons["video-generate-subtitles"]
            XCTAssertTrue(generate.waitForExistence(timeout: 5))
            app.buttons["Not now"].tap()
            XCTAssertTrue(wait { !generate.exists && !app.buttons["video-add-subtitles"].exists },
                          "Declining must dismiss the panel and leave playback unobstructed.")
            assertPictureFillsItsPlace(surface, in: app, "after declining transcription")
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
        let cloud = app.buttons["video-book-sync"]
        XCTAssertTrue(cloud.waitForExistence(timeout: 5), app.debugDescription)
        cloud.tap()
        XCTAssertTrue(app.navigationBars["Book Sync"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Connect private library"].waitForExistence(timeout: 5)
                      || app.buttons["Refresh"].exists, app.debugDescription)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Book Sync"].waitForNonExistence(timeout: 5))
        app.buttons["video-add-menu"].tap()
        XCTAssertTrue(app.buttons["Add a folder…"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Play from a drive…"].exists)
        capture(app, "video-add-menu")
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
