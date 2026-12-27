import XCTest
import CryptoKit

/// The cloud manga flow as a reader sees it, against the real local sync server that
/// tools/test_ios_parity.py starts with the Android corpus: the server's manga is listed under
/// Not downloaded, a tap shows its progress at once, it moves onto the shelf when its download
/// finishes, and it opens at the page Android saved.
final class CloudMangaDownloadUITests: XCTestCase {
    @MainActor func testTappedMangaShowsProgressMovesOntoTheShelfAndOpensAtItsPage() async throws {
        let environment = ProcessInfo.processInfo.environment
        let url = try XCTUnwrap(environment["HOSHI_KV_BASE_URL"], "Run tools/test_ios_parity.py, which starts the sync test server")
        let token = try XCTUnwrap(environment["HOSHI_KV_TOKEN"])
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_SYNC_URL"] = url
        app.launchEnvironment["HOSHI_UI_TESTING_SYNC_TOKEN"] = token
        app.launch()
        XCUIDevice.shared.orientation = .portrait

        let section = app.buttons["cloud-manga-section"]
        XCTAssertTrue(section.waitForExistence(timeout: 30), "the server's manga is listed: \(app.debugDescription)")
        capture(app, "cloud-not-downloaded")
        section.tap()
        let cover = app.buttons["cloud-manga-integration_manga"]
        XCTAssertTrue(cover.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(cover.label, "Download Integration Manga")
        // A slow server, so the download is still running while the test looks at it.
        try await slowNextDownload(url: url, token: token, key: "books/integration_manga/payload.zip", seconds: 4)
        cover.tap()

        // The cell changes the moment it is tapped: no tap goes without visible progress.
        let status = app.staticTexts["cloud-manga-status-integration_manga"]
        XCTAssertTrue(status.waitForExistence(timeout: 2), "a tap shows progress at once: \(app.debugDescription)")
        XCTAssertTrue(["Waiting…", "Downloading…"].contains { status.label.hasPrefix($0) }, status.label)
        let downloading = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in status.label.hasPrefix("Downloading…") }, object: nil)
        // The tap may wait for the launch sync to finish before its transfer starts.
        XCTAssertEqual(XCTWaiter.wait(for: [downloading], timeout: 30), .completed, status.label)
        XCTAssertFalse(cover.isEnabled, "a downloading manga cannot be tapped again")
        XCTAssertTrue(app.buttons["Cancel"].exists)
        capture(app, "cloud-downloading")

        // It leaves Not downloaded and is on its shelf; never missing from both in between.
        let shelfBook = app.staticTexts["Integration Manga"].firstMatch
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !cover.exists && shelfBook.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 60), .completed, app.debugDescription)
        XCTAssertFalse(app.buttons["cloud-manga-section"].exists, "nothing is left to download")
        capture(app, "cloud-on-shelf")

        shelfBook.tap()
        let probe = app.staticTexts["manga-viewport-probe"]
        XCTAssertTrue(probe.waitForExistence(timeout: 15), app.debugDescription)
        let onAndroidsPage = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in probe.label.hasPrefix("page=3;") }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [onAndroidsPage], timeout: 10), .completed, "opens at Android's bookmark: \(probe.label)")
        capture(app, "cloud-opened-at-android-page")
    }

    /// Only the loopback test library receives this generated clip. A fresh launch
    /// clears the fixture directory, simulating a second device with no video files.
    @MainActor func testThreeVideoFilesUploadAndReopenWithTranslation() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let url = try XCTUnwrap(environment["HOSHI_KV_BASE_URL"])
        guard URL(string: url)?.host == "127.0.0.1" else { return XCTFail("A loopback test server is required.") }
        let app = XCUIApplication()
        app.launchEnvironment["HOSHI_UI_TESTING"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_SYNC_URL"] = url
        app.launchEnvironment["HOSHI_UI_TESTING_SYNC_TOKEN"] = try XCTUnwrap(environment["HOSHI_KV_TOKEN"])
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO"] = "1"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_SECONDS"] = "150"
        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_TRANSLATIONS"] = "1"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let reveal = app.buttons["video-translation"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 60), app.debugDescription)
        app.buttons["video-back"].tap()
        let sync = app.buttons["video-book-sync"]
        XCTAssertTrue(sync.waitForExistence(timeout: 10), app.debugDescription)
        sync.tap()
        let upload = app.buttons["Upload Test Clip"]
        XCTAssertTrue(upload.waitForExistence(timeout: 10), app.debugDescription)
        func waitUntil(_ element: XCUIElement, _ predicate: String) {
            let condition = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: element)
            XCTAssertEqual(XCTWaiter.wait(for: [condition], timeout: 30), .completed, app.debugDescription)
        }
        waitUntil(upload, "enabled == true")
        upload.tap()
        let confirm = app.buttons["video-upload-confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
        confirm.tap()
        let more = app.buttons["More options for Test Clip"]
        XCTAssertTrue(more.waitForExistence(timeout: 30), app.debugDescription)
        more.tap()
        app.buttons["Upload again…"].tap()
        let picker = app.buttons["video-upload-show"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5), app.debugDescription)
        picker.tap()
        app.buttons["New show…"].tap()
        let name = app.textFields["video-upload-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5), app.debugDescription)
        name.tap()
        name.typeText("Test Show")
        waitUntil(confirm, "enabled == true")
        capture(app, "video-create-show")
        confirm.tap()
        let folder = app.buttons["video-cloud-show-test show"]
        XCTAssertTrue(folder.waitForExistence(timeout: 30), app.debugDescription)
        waitUntil(folder, "value == 'Folder'")
        capture(app, "video-show-published")
        // The next launch simulates a second device. Only the disposable
        // loopback server gets this picture, separately from the video index.
        let key = SHA256.hash(data: Data("test show".utf8)).map { String(format: "%02x", $0) }.joined()
        let address = try XCTUnwrap(URL(string: url + "/v1/kv/videos/v1/artwork/\(key)/cover.jpg"))
        var request = URLRequest(url: address)
        request.httpMethod = "PUT"
        request.setValue("Bearer " + (try XCTUnwrap(environment["HOSHI_KV_TOKEN"])), forHTTPHeaderField: "Authorization")
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        if let fixture = environment["HOSHI_VIDEO_ARTWORK_FILE"] {
            request.httpBody = try Data(contentsOf: URL(fileURLWithPath: fixture))
        } else {
            let card = UIGraphicsImageRenderer(size: CGSize(width: 140, height: 200)).image { drawing in
                UIColor.systemIndigo.setFill()
                drawing.fill(CGRect(x: 0, y: 0, width: 140, height: 200))
                UIImage(systemName: "film")?.withTintColor(.white).draw(in: CGRect(x: 32, y: 62, width: 76, height: 76))
            }
            request.httpBody = try XCTUnwrap(card.jpegData(compressionQuality: 0.9))
        }
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        app.terminate()

        app.launchEnvironment["HOSHI_UI_TESTING_VIDEO_FILES"] = "[]"
        app.launch()
        XCTAssertTrue(sync.waitForExistence(timeout: 20), app.debugDescription)
        sync.tap()
        let download = app.buttons["Download Test Clip"]
        XCTAssertTrue(download.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(folder.waitForExistence(timeout: 10), app.debugDescription)
        waitUntil(folder, "value == 'Cover artwork'")
        capture(app, "video-up-next")
        folder.tap()
        XCTAssertTrue(app.staticTexts["Episode 1"].waitForExistence(timeout: 10), app.debugDescription)
        let token = try XCTUnwrap(environment["HOSHI_KV_TOKEN"])
        try await slowNextDownload(url: url, token: token, key: "videos/v1/files/", seconds: 0.35,
                                   count: 3, chunkDelay: 0.09)
        download.tap()
        // iPad exposes both the sheet and the underlying library's transfer row.
        let cancel = app.buttons.matching(NSPredicate(format: "label == %@", "Cancel transfer of Test Clip")).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertFalse(app.alerts.firstMatch.exists, "Starting a transfer needs no confirmation.")
        waitUntil(cancel, "value != '0%' AND value != '100%' AND value != 'Queued' AND value != nil")
        capture(app, "video-downloading")
        app.buttons["Done"].tap()
        XCTAssertTrue(sync.waitForExistence(timeout: 5), app.debugDescription)
        let localFolder = app.buttons["video-local-show-test show"]
        XCTAssertTrue(localFolder.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertFalse(reveal.exists, "A download must never start the player.")
        waitUntil(localFolder, "value == 'Cover artwork'")
        capture(app, "video-library-folders")
        localFolder.tap()
        let movie = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'video-row-'")).firstMatch
        XCTAssertTrue(movie.waitForExistence(timeout: 10), app.debugDescription)
        let artwork = app.buttons["video-show-artwork"]
        XCTAssertTrue(artwork.waitForExistence(timeout: 5), app.debugDescription)
        capture(app, "video-local-episodes")
        sync.tap()
        XCTAssertTrue(folder.waitForExistence(timeout: 15), app.debugDescription)
        folder.tap()
        let play = app.buttons["Play Test Clip"]
        XCTAssertTrue(play.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(download.exists)
        capture(app, "video-ready-to-play")
        play.tap()
        // XCUI can wait for the entire clip to finish while synchronizing animations.
        // Verify the downloaded Japanese track, then seek to the exact translated cue.
        let transcript = app.buttons["video-subtitle-list"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 20), app.debugDescription)
        waitUntil(transcript, "enabled == true")
        transcript.tap()
        let line = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "本を読みます。")).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 10), app.debugDescription)
        line.tap()
        XCTAssertTrue(reveal.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(app.webViews["current-subtitle"].waitForExistence(timeout: 10))
        reveal.tap()
        XCTAssertTrue(app.staticTexts["I read a book."].waitForExistence(timeout: 10), app.debugDescription)
        capture(app, "video-downloaded-translation")
    }

    private func slowNextDownload(url: String, token: String, key: String, seconds: Double,
                                  count: Int = 1, chunkDelay: Double = 0) async throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: url + "/_test/download_next")))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["pathPrefix": "/v1/kv/" + key, "firstByteDelay": seconds,
                                                                    "count": count, "chunkDelay": chunkDelay])
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
