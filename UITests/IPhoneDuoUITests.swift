import XCTest
import UIKit

/// Live fold/unfold/rotation UI tests for iPhone Duo (`XCUIHinge`).
/// Skips cleanly on devices without a hinge.
///
/// On iPhone Duo (`nativeOrientation = 270` for the inner panel):
/// - Folded (`hinge.angle = 0`, `.portrait`): cover display `466 × 678` (upright portrait).
/// - Unfolded upright like a book (`hinge.angle = .pi`, `.portrait`): inner display `951 × 669` (wide landscape).
/// - Unfolded rotated 90° (`hinge.angle = .pi`, `.landscapeLeft`): inner display `669 × 951` (tall portrait).
final class IPhoneDuoUITests: XCTestCase {

    // MARK: - Tests

    /// Verifies tab navigation across all 5 tabs, free switching between unfolded wide (`951×669`)
    /// and unfolded tall (`669×951`) postures, non-colliding tab placement, and clean upright
    /// return when folded back to the cover display (`466×678`).
    @MainActor func testBookshelfTabsNavigationAndRotationAcrossFoldAndUnfold() throws {
        let hinge = try requireHinge()
        continueAfterFailure = false
        addTeardownBlock { @MainActor in
            hinge.angle = 0
            XCUIDevice.shared.orientation = .portrait
        }

        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        hinge.angle = 0
        XCUIDevice.shared.orientation = .portrait
        app.launch()

        XCTAssertTrue(tabButton("Books", in: app).waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(waitForCanvas(app, expanded: false), "Expected folded cover display: \(canvasSize(in: app))")
        assertTabsNotFloatingAtTop(in: app, context: "folded cover")
        capture(app, "duo-01-folded-books")

        for title in ["Podcasts", "Video", "Settings", "Books"] {
            let tab = tabButton(title, in: app)
            XCTAssertTrue(tab.waitForExistence(timeout: 5) && tab.isHittable,
                          "Folded tab \(title) must be hittable: \(app.debugDescription)")
            tab.tap()
            XCTAssertTrue(wait { tab.isSelected }, "Folded tab \(title) must become selected")
        }

        // Unfold live like a book: inner display enters wide landscape (951×669).
        hinge.angle = .pi
        XCTAssertTrue(waitForCanvas(app, expanded: true), "Expected unfolded inner display: \(canvasSize(in: app))")
        XCTAssertTrue(wait(10) { isWideCanvas(in: app) }, "Unfolded Duo should enter wide landscape: \(canvasSize(in: app))")
        assertTabsNotFloatingAtTop(in: app, context: "unfolded wide landscape")
        capture(app, "duo-02-unfolded-books-landscape")

        tabButton("Podcasts", in: app).tap()
        XCTAssertTrue(app.navigationBars["Japanese Podcasts"].waitForExistence(timeout: 10), app.debugDescription)
        assertTabsNotFloatingAtTop(in: app, context: "unfolded podcasts landscape")
        capture(app, "duo-03-unfolded-podcasts-landscape")

        tabButton("Video", in: app).tap()
        XCTAssertTrue(app.navigationBars["Video"].waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "duo-04-unfolded-video-tab-landscape")

        tabButton("Settings", in: app).tap()
        XCTAssertTrue(app.buttons["settings-manga"].waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "duo-05-unfolded-settings-landscape")

        // Turn the unfolded Duo 90° into tall portrait (669×951) and verify Books + bottom tab bar.
        tabButton("Books", in: app).tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait(10) { !isWideCanvas(in: app) }, "Unfolded Duo must also rotate to tall portrait: \(canvasSize(in: app))")
        assertTabsNotFloatingAtTop(in: app, context: "unfolded tall portrait")
        capture(app, "duo-06-unfolded-books-portrait")

        // Live fold back to cover display while held sideways: must snap cleanly back to upright portrait.
        hinge.angle = 0
        XCTAssertTrue(waitForCanvas(app, expanded: false), "Expected folded cover display after live fold: \(canvasSize(in: app))")
        XCTAssertTrue(wait(10) { !isWideCanvas(in: app) },
                      "Folded Duo cover display should return to upright portrait: \(canvasSize(in: app))")
        for title in ["Books", "Dictionary", "Podcasts", "Video", "Settings"] {
            let tab = tabButton(title, in: app)
            XCTAssertTrue(tab.waitForExistence(timeout: 5) && tab.isHittable,
                          "Re-folded tab \(title) must stay hittable")
        }
    }

    /// Typing in Dictionary search must survive live unfold and fold transitions without wiping input.
    @MainActor func testDictionarySearchPreservesInputAcrossLiveFoldAndUnfold() throws {
        let hinge = try requireHinge()
        continueAfterFailure = false
        addTeardownBlock { @MainActor in
            hinge.angle = 0
            XCUIDevice.shared.orientation = .portrait
        }

        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        hinge.angle = 0
        XCUIDevice.shared.orientation = .portrait
        app.launch()

        let dictTab = tabButton("Dictionary", in: app)
        XCTAssertTrue(dictTab.waitForExistence(timeout: 20), app.debugDescription)
        dictTab.tap()

        let search = app.textFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10), app.debugDescription)
        search.tap()
        search.typeText("日本語")
        XCTAssertTrue(wait { (search.value as? String)?.contains("日本語") == true },
                      "Expected typed query before unfold, got \(String(describing: search.value))")
        capture(app, "duo-07-folded-dictionary")

        // Unfold live: search text must remain intact (CustomSearchField must not wipe or re-selectAll).
        hinge.angle = .pi
        XCTAssertTrue(waitForCanvas(app, expanded: true), "Expected unfolded display: \(canvasSize(in: app))")
        XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue((search.value as? String)?.contains("日本語") == true,
                      "Unfolding must preserve Dictionary search text, got \(String(describing: search.value))")
        capture(app, "duo-08-unfolded-dictionary-landscape")

        // Fold back live: search text must still remain intact.
        hinge.angle = 0
        XCTAssertTrue(waitForCanvas(app, expanded: false), "Expected folded display: \(canvasSize(in: app))")
        XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue((search.value as? String)?.contains("日本語") == true,
                      "Re-folding must preserve Dictionary search text, got \(String(describing: search.value))")
    }

    /// Manga reader and dictionary popup must dismiss cleanly on live fold/unfold, support both
    /// unfolded wide and tall postures, and reopen a properly bounded popup in the new geometry.
    @MainActor func testMangaReaderAndPopupSurviveLiveFoldUnfoldAndRotation() throws {
        let hinge = try requireHinge()
        continueAfterFailure = false
        addTeardownBlock { @MainActor in
            hinge.angle = 0
            XCUIDevice.shared.orientation = .portrait
        }

        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_ZOOM"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_MANGA_LOOKUP"] = "1"
        app.launchArguments += ["-mangaSingleTapLookup", "NO", "-mangaShowFurigana", "NO"]
        hinge.angle = 0
        XCUIDevice.shared.orientation = .portrait
        app.launch()

        let fixture = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "IDB Zoom Fixture")).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 20), app.debugDescription)
        fixture.tap()

        let actionProbe = app.descendants(matching: .any)["manga-action-layout-probe"].firstMatch
        XCTAssertTrue(actionProbe.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(wait(10) { actionProbe.label.hasPrefix("[") }, actionProbe.label)
        capture(app, "duo-09-folded-manga")

        // Reveal an OCR bubble and tap a word to open the dictionary popup while folded.
        let bubble = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "犬")).firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 10), app.debugDescription)
        bubble.tap()
        try tapWordInsideBubble(bubble, expectingPopupText: "Fixture dog definition", in: app)
        let popupText = app.staticTexts["Fixture dog definition"].firstMatch
        XCTAssertTrue(popupText.waitForExistence(timeout: 10), "Dictionary popup should appear while folded: \(app.debugDescription)")
        capture(app, "duo-10-folded-manga-popup")

        // Unfold live: popup must dismiss cleanly rather than hanging at stale folded coordinates.
        hinge.angle = .pi
        XCTAssertTrue(waitForCanvas(app, expanded: true), "Expected unfolded inner display: \(canvasSize(in: app))")
        XCTAssertTrue(wait(10) { !popupText.exists }, "Popup must dismiss when geometry changes on unfold")
        XCTAssertTrue(wait(10) { isWideCanvas(in: app) }, "Unfolded manga should enter wide landscape: \(canvasSize(in: app))")
        capture(app, "duo-11-unfolded-manga-landscape")

        // Open a fresh dictionary popup in unfolded landscape and verify it stays inside the window.
        XCTAssertTrue(bubble.waitForExistence(timeout: 10), app.debugDescription)
        bubble.tap()
        try tapWordInsideBubble(bubble, expectingPopupText: "Fixture dog definition", in: app)
        XCTAssertTrue(popupText.waitForExistence(timeout: 10), "Dictionary popup should open in unfolded landscape")
        let windowFrame = app.windows.firstMatch.frame
        XCTAssertGreaterThanOrEqual(popupText.frame.minX, windowFrame.minX)
        XCTAssertLessThanOrEqual(popupText.frame.maxX, windowFrame.maxX)
        XCTAssertGreaterThanOrEqual(popupText.frame.minY, windowFrame.minY)
        XCTAssertLessThanOrEqual(popupText.frame.maxY, windowFrame.maxY)
        capture(app, "duo-12-unfolded-manga-popup-landscape")

        // Rotate unfolded manga 90° into tall portrait: popup must dismiss cleanly.
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait(10) { !isWideCanvas(in: app) }, "Unfolded manga should rotate to tall portrait: \(canvasSize(in: app))")
        XCTAssertTrue(wait(10) { !popupText.exists }, "Popup must dismiss when rotating unfolded manga")
        capture(app, "duo-13-unfolded-manga-portrait")

        // Fold back live: back button must cleanly return to Bookshelf.
        hinge.angle = 0
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitForCanvas(app, expanded: false), "Expected folded display: \(canvasSize(in: app))")
        let back = app.descendants(matching: .any)["manga-back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(fixture.waitForExistence(timeout: 10), "Returning from manga must show bookshelf")
    }

    /// Video player on unfolded Duo plays in wide landscape, dismisses its lookup card on live fold,
    /// continues rendering on the cover display, and keeps wide landscape when closed while unfolded.
    @MainActor func testVideoPlayerRotationAndLiveFoldUnfold() throws {
        let hinge = try requireHinge()
        continueAfterFailure = false
        addTeardownBlock { @MainActor in
            hinge.angle = 0
            XCUIDevice.shared.orientation = .portrait
        }

        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_SIZE"] = "1280x720"
        hinge.angle = .pi
        XCUIDevice.shared.orientation = .portrait
        app.launch()

        XCTAssertTrue(waitForCanvas(app, expanded: true), "Expected unfolded Duo on launch: \(canvasSize(in: app))")
        XCTAssertTrue(wait(10) { isWideCanvas(in: app) }, "Unfolded Duo held upright should be wide landscape: \(canvasSize(in: app))")

        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-row-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60), app.debugDescription)
        row.tap()

        let surface = app.otherElements["video-surface"]
        XCTAssertTrue(surface.waitForExistence(timeout: 20), app.debugDescription)
        assertPictureFillsItsPlace(surface, in: app, "on unfolded Duo")
        let subtitle = app.webViews["current-subtitle"]
        XCTAssertTrue(subtitle.waitForExistence(timeout: 15), app.debugDescription)
        capture(app, "duo-14-unfolded-video-landscape")

        let word = subtitle.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "本")).firstMatch
        XCTAssertTrue(word.waitForExistence(timeout: 10), app.debugDescription)
        word.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.75)).tap()
        let play = app.buttons["video-play-pause"]
        XCTAssertTrue(wait { play.label == "Play" }, "Word tap pauses playback")
        XCTAssertTrue(app.otherElements["video-dismiss-popup"].waitForExistence(timeout: 10),
                      "Dictionary card overlay appears over unfolded video")
        capture(app, "duo-15-unfolded-video-popup")

        // Fold live while video lookup popup is open: popup dismisses cleanly and video stays alive on cover display.
        hinge.angle = 0
        XCTAssertTrue(waitForCanvas(app, expanded: false), "Expected folded display: \(canvasSize(in: app))")
        XCTAssertTrue(wait(10) { !app.otherElements["video-dismiss-popup"].exists },
                      "Video lookup overlay must dismiss on live fold")
        XCTAssertTrue(wait { play.isHittable && play.label == "Play" }, "Closing the lookup during a fold must leave playback paused")
        assertPictureFillsItsPlace(surface, in: app, "paused on the cover display")
        capture(app, "duo-16-folded-video")

        play.tap()
        XCTAssertTrue(wait { play.label == "Pause" })
        let clock = app.staticTexts["video-time"]
        let start = clock.label
        XCTAssertTrue(wait { clock.label != start }, "The video clock must advance after the fold")

        hinge.angle = .pi
        XCTAssertTrue(waitForCanvas(app, expanded: true), "Expected inner display after unfolding")
        hinge.angle = .pi / 2
        assertPictureFillsItsPlace(surface, in: app, "with the hinge at 90°")
        hinge.angle = .pi
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait(10) { !isWideCanvas(in: app) })
        assertPictureFillsItsPlace(surface, in: app, "on the tall inner display")
        capture(app, "duo-16b-video-portrait")

        XCUIDevice.shared.orientation = .portrait

        // Unfold back into wide landscape and leave the player: unfolded Duo must stay in wide landscape!
        hinge.angle = .pi
        XCTAssertTrue(waitForCanvas(app, expanded: true), "Expected unfolded display: \(canvasSize(in: app))")
        XCTAssertTrue(wait(10) { isWideCanvas(in: app) }, "Unfolded video should be wide landscape: \(canvasSize(in: app))")
        assertPictureFillsItsPlace(surface, in: app, "back on the wide inner display")
        let toggleControls = app.buttons["video-toggle-controls"]
        if !app.buttons["video-back"].waitForExistence(timeout: 3),
           toggleControls.exists && toggleControls.label == "Show controls" {
            toggleControls.tap()
        }
        XCTAssertTrue(wait(5) { app.buttons["video-back"].exists && app.buttons["video-back"].isHittable }, app.debugDescription)
        app.buttons["video-back"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Leaving player returns to video list")
        XCTAssertTrue(wait(5) { isWideCanvas(in: app) },
                      "Closing video on unfolded Duo must stay in wide landscape, got \(canvasSize(in: app))")
    }

    /// Podcast transcript, dictionary popup, and compact playback controls survive folded, unfolded
    /// wide landscape, unfolded tall portrait, and half-open hinge states.
    @MainActor func testPodcastTranscriptAndControlsSurviveLiveFoldUnfold() throws {
        let hinge = try requireHinge()
        continueAfterFailure = false
        addTeardownBlock { @MainActor in
            hinge.angle = 0
            XCUIDevice.shared.orientation = .portrait
        }

        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING_PODCAST"] = "1"
        hinge.angle = 0
        XCUIDevice.shared.orientation = .portrait
        app.launch()

        let transcript = app.webViews["podcast-transcript-lines"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 15), app.debugDescription)
        let player = app.buttons["podcast-play-pause"]
        XCTAssertTrue(player.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(player.isHittable, "Compact folded Duo podcast play/pause button must be hittable")
        XCTAssertLessThanOrEqual(player.frame.maxY, app.windows.firstMatch.frame.maxY + 2)
        capture(app, "duo-17-folded-podcast")

        // Tap the first word ("本") in the second transcript line to open the dictionary card while folded.
        let sentence = transcript.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "本")).firstMatch
        XCTAssertTrue(sentence.waitForExistence(timeout: 10), app.debugDescription)
        let tapOffset = sentence.label.count > 6 ? CGVector(dx: 0.06, dy: 0.25) : CGVector(dx: 0.25, dy: 0.75)
        sentence.coordinate(withNormalizedOffset: tapOffset).tap()
        XCTAssertTrue(wait(10) {
            app.webViews.allElementsBoundByIndex.contains { $0.frame != transcript.frame && $0.staticTexts["本"].firstMatch.exists }
        }, "Podcast dictionary card should open on folded Duo: \(app.debugDescription)")
        capture(app, "duo-18-folded-podcast-popup")

        // Unfold live into wide landscape: transcript & controls stay visible and usable.
        hinge.angle = .pi
        XCTAssertTrue(waitForCanvas(app, expanded: true), "Expected unfolded inner display: \(canvasSize(in: app))")
        XCTAssertTrue(wait(10) { isWideCanvas(in: app) }, "Unfolded podcast should enter wide landscape: \(canvasSize(in: app))")
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        XCTAssertTrue(player.waitForExistence(timeout: 5))
        XCTAssertTrue(player.isHittable, "Unfolded landscape podcast play/pause button must be hittable")
        capture(app, "duo-19-unfolded-podcast-landscape")

        // Rotate unfolded podcast into tall portrait too.
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(wait(10) { !isWideCanvas(in: app) }, "Unfolded podcast should rotate to tall portrait: \(canvasSize(in: app))")
        XCTAssertTrue(wait(5) { player.isHittable }, "Unfolded portrait podcast play/pause button must be hittable")
        capture(app, "duo-20-unfolded-podcast-portrait")

        // Half-open hinge angle (flex / tabletop posture): no crash, controls remain hittable.
        hinge.angle = .pi / 2
        XCTAssertTrue(wait(5) { transcript.exists && player.exists && player.isHittable },
                      "Transcript and controls must stay mounted and hittable at half-open hinge")
        capture(app, "duo-21-halfopen-podcast")
    }

    /// Scrolling a book whose paragraphs are taller than the screen, a live unfold and fold return to
    /// the sentence that was being read, not to the start of its paragraph.
    @MainActor func testScrollingBookKeepsItsPlaceInsideALongParagraphAcrossFold() throws {
        let hinge = try requireHinge()
        continueAfterFailure = false
        addTeardownBlock { @MainActor in
            hinge.angle = 0
            XCUIDevice.shared.orientation = .portrait
        }
        let app = XCUIApplication()
        hinge.angle = 0
        XCUIDevice.shared.orientation = .portrait
        let paragraph = try openLongParagraph(in: app, continuous: true)
        let page = app.webViews.firstMatch
        /// How much of the first paragraph has scrolled off the top, from 0 to 1. XCUITest does not
        /// report this for text scrolled sideways; ReaderLifetimeTests covers vertical writing.
        func place() -> Double {
            guard page.exists, paragraph.exists else { return -1 }
            return (page.frame.minY - paragraph.frame.minY) / max(1, paragraph.frame.height)
        }
        // A second run finds the book where the first one left it.
        for _ in 0..<6 where place() < 0.3 {
            page.swipeUp(velocity: .slow)
            _ = wait(1.5) { false }
        }
        let before = place()
        XCTAssertGreaterThan(before, 0.3, "The page should have scrolled into the paragraph")
        XCTAssertLessThan(before, 0.9, "The page should still be inside the paragraph")
        capture(app, "duo-22-folded-paragraph")

        hinge.angle = .pi
        XCTAssertTrue(waitForCanvas(app, expanded: true), "Expected the inner display: \(canvasSize(in: app))")
        XCTAssertTrue(wait(15) { abs(place() - before) < 0.05 }, "Unfolding moved the page from \(before) to \(place())")
        capture(app, "duo-23-unfolded-paragraph")
        hinge.angle = 0
        XCTAssertTrue(waitForCanvas(app, expanded: false), "Expected the cover display: \(canvasSize(in: app))")
        XCTAssertTrue(wait(15) { abs(place() - before) < 0.05 }, "Folding moved the page from \(before) to \(place())")
    }

    /// The page takes up as much of the display it was unfolded onto as it does when opened there.
    @MainActor func testBookFillsTheInnerDisplayAfterUnfolding() throws {
        let hinge = try requireHinge()
        continueAfterFailure = false
        addTeardownBlock { @MainActor in
            hinge.angle = 0
            XCUIDevice.shared.orientation = .portrait
        }
        let app = XCUIApplication()
        hinge.angle = 0
        XCUIDevice.shared.orientation = .portrait
        _ = try openLongParagraph(in: app, continuous: false)
        let page = app.webViews.firstMatch
        let folded = page.frame

        hinge.angle = .pi
        XCTAssertTrue(waitForCanvas(app, expanded: true), "Expected the inner display: \(canvasSize(in: app))")
        _ = wait(3) { false }
        let unfolded = page.frame
        capture(app, "duo-24-unfolded-book")
        hinge.angle = 0
        XCTAssertTrue(waitForCanvas(app, expanded: false), "Expected the cover display: \(canvasSize(in: app))")
        _ = wait(3) { false }
        XCTAssertEqual(page.frame, folded, "Folding again should give the cover display's page")

        app.terminate()
        hinge.angle = .pi
        _ = try openLongParagraph(in: app, continuous: false)
        XCTAssertEqual(unfolded.minY, page.frame.minY, accuracy: 1, "The page starts lower than when it is opened unfolded")
        XCTAssertEqual(unfolded.height, page.frame.height, accuracy: 1)
        XCTAssertEqual(unfolded.width, page.frame.width, accuracy: 1)
    }

    /// The Popup Cards page offers the sizes of the display it is on after a live fold.
    @MainActor func testPopupCardSettingsFollowALiveFold() throws {
        let hinge = try requireHinge()
        continueAfterFailure = false
        addTeardownBlock { @MainActor in
            hinge.angle = 0
            XCUIDevice.shared.orientation = .portrait
        }
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        // The app's own sizes, whatever is stored: a card of a chosen height can fit both displays.
        app.launchArguments += ["-popupWidth", "<integer>240</integer>", "-popupHeight", "<integer>170</integer>",
                                "-popupFullWidth", "<false/>", "-dictionaryCardStyle", "none"]
        hinge.angle = .pi
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let settings = tabButton("Settings", in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 20), app.debugDescription)
        settings.tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Popup Cards")).firstMatch
        func open() {
            for _ in 0..<4 where !(row.exists && row.isHittable) { app.swipeUp() }
            XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
            row.tap()
        }
        let height = app.sliders["card-height"]
        /// The height on offer once it has stopped changing.
        func offered() -> String {
            XCTAssertTrue(height.waitForExistence(timeout: 10), app.debugDescription)
            _ = wait(2) { false }
            return "\(height.value ?? "")"
        }
        open()
        let unfolded = offered()
        hinge.angle = 0
        XCTAssertTrue(waitForCanvas(app, expanded: false), "Expected the cover display: \(canvasSize(in: app))")
        let afterFold = offered()
        // A fresh start on the cover display, where the page has never seen the larger one.
        app.terminate()
        app.launch()
        XCTAssertTrue(settings.waitForExistence(timeout: 20), app.debugDescription)
        settings.tap()
        open()
        let fresh = offered()
        XCTAssertNotEqual(unfolded, fresh, "the two displays must call for different cards")
        XCTAssertEqual(afterFold, fresh, "the page kept the unfolded display's size")
    }

    /// A fold draws the manga page again. The keyboard stays with the Go to page field meanwhile.
    @MainActor func testGoToPageKeepsItsKeyboardAcrossFold() throws {
        let hinge = try requireHinge()
        continueAfterFailure = false
        addTeardownBlock { @MainActor in
            hinge.angle = 0
            XCUIDevice.shared.orientation = .portrait
        }
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_ZOOM"] = "1"
        hinge.angle = 0
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let fixture = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "IDB Zoom Fixture")).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 20), app.debugDescription)
        fixture.tap()
        let menu = app.descendants(matching: .any)["manga-options-menu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 15), app.debugDescription)
        menu.tap()
        app.buttons["Go to page"].tap()
        let field = app.textFields["manga-go-to-page-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(wait { (field.value(forKey: "hasKeyboardFocus") as? Bool) == true }, "The field should open ready to type")
        for (angle, expanded) in [(Double.pi, true), (0, false)] {
            hinge.angle = angle
            XCTAssertTrue(waitForCanvas(app, expanded: expanded), "\(canvasSize(in: app))")
            // The page is drawn again within a second or two; give it time to take the keyboard.
            _ = wait(4) { false }
            XCTAssertTrue(field.exists, "The dialog should stay open")
            XCTAssertTrue((field.value(forKey: "hasKeyboardFocus") as? Bool) == true,
                          "\(expanded ? "Unfolding" : "Folding") took the keyboard from the field")
        }
    }

    /// Launches the app and opens the made-up book below. Returns its first paragraph.
    @MainActor private func openLongParagraph(in app: XCUIApplication, continuous: Bool) throws -> XCUIElement {
        let title = "DuoLongParagraph"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(title + ".epub")
        try XCTUnwrap(Data(base64Encoded: Self.longParagraphBook, options: .ignoreUnknownCharacters)).write(to: file)
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchArguments = ["-continuousMode", continuous ? "<true/>" : "<false/>", "-verticalWriting", "<false/>"]
        app.launch()
        XCTAssertTrue(tabButton("Books", in: app).waitForExistence(timeout: 20), app.debugDescription)
        let book = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        if !book.waitForExistence(timeout: 2) { app.open(file) }
        XCTAssertTrue(book.waitForExistence(timeout: 30), app.debugDescription)
        book.tap()
        let paragraph = app.webViews.firstMatch.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "1の1。")).firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 20), app.debugDescription)
        return paragraph
    }

    /// An EPUB of made-up text: one chapter of three paragraphs, each 40 numbered sentences without
    /// kanji, which the reader keeps as one piece of text.
    private static let longParagraphBook = """
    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
    """

    // MARK: - Helpers

    @MainActor private func requireHinge() throws -> XCUIHinge {
        guard let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires iPhone Duo hinge.")
        }
        return hinge
    }

    /// Finds a tab button across both standard bottom TabBar (`app.tabBars.buttons`) and
    /// iPhone Duo's right-edge Liquid Glass rail (`app.buttons`).
    @MainActor private func tabButton(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.hoshiTabButton(title)
    }

    /// Uses the main window frame (which tracks the active interface orientation on iPhone Duo,
    /// whereas `app.frame` stays in the inner panel's portrait-native coordinates).
    @MainActor private func canvasSize(in app: XCUIApplication) -> CGSize {
        let windowSize = app.windows.firstMatch.frame.size
        if windowSize.width > 100 && windowSize.height > 100 { return windowSize }
        return app.frame.size
    }

    @MainActor private func isWideCanvas(in app: XCUIApplication) -> Bool {
        let size = canvasSize(in: app)
        return size.width > size.height
    }

    @MainActor private func waitForCanvas(_ app: XCUIApplication, expanded: Bool, timeout: TimeInterval = 12) -> Bool {
        wait(timeout) {
            let size = self.canvasSize(in: app)
            let minSide = min(size.width, size.height)
            return expanded ? minSide >= 600 : (minSide > 0 && minSide < 600)
        }
    }

    /// Confirms tabs never float in the top navigation bar (which would collide with controls
    /// like `PodcastSourcePicker`). On Duo they sit in the lower right rail or bottom pill.
    @MainActor private func assertTabsNotFloatingAtTop(in app: XCUIApplication, context: String,
                                                       file: StaticString = #filePath, line: UInt = #line) {
        let books = tabButton("Books", in: app)
        XCTAssertTrue(books.waitForExistence(timeout: 5), "Books tab missing (\(context))", file: file, line: line)
        XCTAssertGreaterThan(books.frame.minY, 140,
                             "Tabs should not float in top bar on iPhone Duo (\(context)); frame=\(books.frame), canvas=\(canvasSize(in: app))",
                             file: file, line: line)
    }

    @MainActor private func tapWordInsideBubble(_ bubble: XCUIElement, expectingPopupText: String, in app: XCUIApplication) throws {
        let expected = app.staticTexts[expectingPopupText].firstMatch
        // Target the bubble's own normalized coordinate space so folded/unfolded rotation never shifts offsets.
        let offsets: [CGVector] = [
            CGVector(dx: 0.72, dy: 0.50),
            CGVector(dx: 0.65, dy: 0.50),
            CGVector(dx: 0.55, dy: 0.50),
            CGVector(dx: 0.72, dy: 0.35),
            CGVector(dx: 0.72, dy: 0.65),
            CGVector(dx: 0.50, dy: 0.35),
            CGVector(dx: 0.50, dy: 0.65),
            CGVector(dx: 0.30, dy: 0.50)
        ]
        for offset in offsets {
            bubble.coordinate(withNormalizedOffset: offset).tap()
            if expected.waitForExistence(timeout: 1.5) {
                return
            }
        }
        XCTFail("Tapping OCR bubble did not open expected lookup '\(expectingPopupText)'; bubble=\(bubble.frame)")
    }

    @MainActor private func wait(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCUIScreen.main.screenshot()
        if let dir = ProcessInfo.processInfo.environment["HOSHI_DUO_SCREENSHOT_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            // Redraw using the UIImage's display orientation so landscape inner-display captures save upright.
            let image = shot.image
            let format = UIGraphicsImageRendererFormat()
            format.scale = image.scale
            format.opaque = true
            let upright = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }
            let data = upright.pngData() ?? shot.pngRepresentation
            try? data.write(to: url.appendingPathComponent("\(name).png"))
        }
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension XCUIApplication {
    /// Finds a top-level tab button across standard iPhone/iPad TabBars and iPhone Duo's
    /// right-edge Liquid Glass navigation rail (which UIKit exposes as Toolbar buttons).
    @MainActor func hoshiTabButton(_ title: String) -> XCUIElement {
        if tabBars.firstMatch.exists {
            let barButton = tabBars.buttons[title]
            if barButton.exists { return barButton }
        }
        return buttons[title].firstMatch
    }

    @MainActor func waitForHoshiTab(_ title: String, timeout: TimeInterval = 15) -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let button = hoshiTabButton(title)
            if button.exists { return button }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return hoshiTabButton(title)
    }
}
