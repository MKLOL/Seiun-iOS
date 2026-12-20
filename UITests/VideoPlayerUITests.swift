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
            XCTAssertTrue(wait { play.isHittable }, "The controls come back: \(app.debugDescription)")
            assertPictureFillsItsPlace(surface, in: app, "on its side with the controls shown")
            capture(app, "video-landscape-controls")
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

    /// The clip is plain grey on a black player. Look at the pixels: VLC can report a picture
    /// while nothing reaches the screen, or draw it at another size than the layout believes.
    @MainActor private func assertPictureFillsItsPlace(_ surface: XCUIElement, in app: XCUIApplication, _ when: String,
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

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
