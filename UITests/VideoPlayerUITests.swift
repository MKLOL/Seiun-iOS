import XCTest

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
        XCTAssertTrue(wait(30) { (surface.value as? String)?.hasPrefix("Video rendered") == true }, "VLC never drew a frame: \(String(describing: surface.value))")
        let play = app.buttons["video-play-pause"]
        XCTAssertTrue(wait { play.label == "Pause" }, "An opened video starts playing.")
        // The clip is plain grey on a black player. Look at the pixels: VLC can report a picture
        // while nothing reaches the screen, or draw it at another size than the layout believes.
        var seen = "no screenshot"
        XCTAssertTrue(wait(10) {
            guard let lit = litArea(around: surface.frame, in: app) else { return false }
            seen = "lit \(lit), surface \(surface.frame), \(String(describing: surface.value))"
            return abs(lit.minX - surface.frame.minX) < 2 && abs(lit.maxX - surface.frame.maxX) < 2
                && abs(lit.minY - surface.frame.minY) < 2 && abs(lit.maxY - surface.frame.maxY) < 2
        }, "The picture does not fill its place on screen: \(seen)")
        XCTAssertEqual(surface.frame.width / surface.frame.height, 16.0 / 9.0, accuracy: 0.02, "The clip keeps its shape.")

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

    /// The tab is part of the ordinary app, and an empty library says how to fill it.
    @MainActor func testVideoTabOffersToAddAVideo() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launch()
        let tab = app.tabBars.buttons["Video"]
        XCTAssertTrue(tab.waitForExistence(timeout: 30), app.debugDescription)
        tab.tap()
        XCTAssertTrue(app.navigationBars["Video"].waitForExistence(timeout: 10), app.debugDescription)
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "video-row-"))
        try XCTSkipIf(rows.count > 0, "This simulator already holds videos; the empty library is checked on a fresh install.")
        XCTAssertTrue(app.buttons["video-add"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["video-add-external"].exists)
        capture(app, "video-empty")
        app.buttons["video-add-menu"].tap()
        XCTAssertTrue(app.buttons["Add a folder…"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Play from a drive…"].exists)
        capture(app, "video-add-menu")
    }

    @MainActor private func wait(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }

    /// The lit rectangle on screen, in points, found along the row and the column through the
    /// middle of `frame`. Everything around the picture is black.
    @MainActor private func litArea(around frame: CGRect, in app: XCUIApplication) -> CGRect? {
        let window = app.windows.firstMatch.frame
        guard let image = XCUIScreen.main.screenshot().image.cgImage, window.width > 0, frame.width > 1, frame.height > 1 else { return nil }
        let scale = CGFloat(image.width) / window.width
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
        let row = min(image.height - 1, max(0, Int(frame.midY * scale))), column = min(image.width - 1, max(0, Int(frame.midX * scale)))
        // Stay near the picture: the header above and the subtitles below are lit too.
        let top = max(0, Int((frame.minY - 20) * scale)), bottom = min(image.height, Int((frame.maxY + 20) * scale))
        let columns = (0..<image.width).filter { lit($0, row) }, rows = (top..<bottom).filter { lit(column, $0) }
        guard let left = columns.first, let right = columns.last, let first = rows.first, let last = rows.last else { return nil }
        return CGRect(x: CGFloat(left) / scale, y: CGFloat(first) / scale, width: CGFloat(right - left + 1) / scale, height: CGFloat(last - first + 1) / scale)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
