import CryptoKit
import XCTest
import UIKit
@testable import Sui_Manga

nonisolated final class CloudMangaParityTests: XCTestCase {
    @MainActor private func makeStore() -> HttpSyncCloudBooks {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-manga-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return HttpSyncCloudBooks(directory: directory)
    }

    private var manifest: HttpSyncPayloadManifest {
        .init(sha256: "sha256:" + String(repeating: "a", count: 64), sizeBytes: 123_456,
              originalName: "Cloud Manga", format: .mokuro, contentSha256: "sha256:" + String(repeating: "b", count: 64))
    }

    @MainActor func testListingDoesNotCreateInstalledBookAndRequestsSurviveReload() throws {
        let store = makeStore()
        XCTAssertTrue(store.recordListed(syncId: "cloud", manifest: manifest, shelfName: "Manga"))
        XCTAssertFalse(store.recordListed(syncId: "cloud", manifest: manifest, shelfName: "Manga"))
        XCTAssertFalse(store.hasRequestedDownloads)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.stagingRoot(syncId: "cloud").path))
        XCTAssertTrue(store.requestDownload(syncId: "cloud"))
        let request = store.record(syncId: "cloud")?.downloadRequestedAt
        store.reload()
        XCTAssertEqual(store.record(syncId: "cloud")?.downloadRequestedAt, request)
        XCTAssertTrue(store.hasRequestedDownloads)
        store.cancelRequest(syncId: "cloud")
        store.reload()
        XCTAssertFalse(store.hasRequestedDownloads)
    }

    @MainActor func testMapCompletionControlsRevealAndFailureCanBeRetried() {
        let store = makeStore()
        store.recordListed(syncId: "cloud", manifest: manifest, shelfName: nil)
        XCTAssertTrue(store.requestDownload(syncId: "cloud"))
        store.failDownload(syncId: "cloud", message: "payload cloud: unreachable")
        XCTAssertEqual(store.hiddenInstalledSyncIds, ["cloud"])
        XCTAssertEqual(store.record(syncId: "cloud")?.downloadError, "payload cloud: unreachable")
        XCTAssertFalse(store.hasRequestedDownloads)
        XCTAssertTrue(store.requestDownload(syncId: "cloud"))
        XCTAssertNil(store.record(syncId: "cloud")?.downloadError)
        store.markAwaitingBookmarkMap(syncId: "cloud")
        XCTAssertEqual(store.hiddenInstalledSyncIds, ["cloud"])
        // Only an exchange that started after the install may show it.
        store.reveal([])
        XCTAssertEqual(store.readySyncIds, ["cloud"])
        store.reveal(["cloud"])
        XCTAssertNil(store.record(syncId: "cloud"))
        XCTAssertTrue(store.hiddenInstalledSyncIds.isEmpty)
    }

    @MainActor func testRemovedRemoteBookCannotKeepItsRequestOrStagingFiles() throws {
        let store = makeStore()
        store.recordListed(syncId: "deleted", manifest: manifest, shelfName: nil)
        XCTAssertTrue(store.requestDownload(syncId: "deleted"))
        let stage = store.stagingRoot(syncId: "deleted")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: stage.appendingPathComponent("part"))
        store.retain(syncIds: [])
        store.reload()
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertFalse(store.requestDownload(syncId: "deleted"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    @MainActor func testHostedDomainUpgradeReopensPendingDownloadsAndReadingState() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = HttpSyncConfig(baseURL: "https://dragos.games/api/book_sync", token: "fixture")
        let current = HttpSyncConfig(baseURL: "https://seiun.moe/api/book_sync", token: "fixture")
        let original = HttpSyncCloudBooks(directory: directory, scope: old)
        XCTAssertTrue(original.recordListed(syncId: "cloud", manifest: manifest, shelfName: "Manga"))
        XCTAssertTrue(original.requestDownload(syncId: "cloud"))
        let upgraded = HttpSyncCloudBooks(directory: directory, scope: current)
        XCTAssertTrue(upgraded.hasRequestedDownloads)
        XCTAssertEqual(upgraded.stagingRoot(syncId: "cloud"), original.stagingRoot(syncId: "cloud"))
        XCTAssertEqual(HttpSyncBatchState.scope(old), HttpSyncBatchState.scope(current))
        let different = HttpSyncConfig(baseURL: current.baseURL, token: "other")
        XCTAssertNotEqual(HttpSyncBatchState.scope(current), HttpSyncBatchState.scope(different))
        upgraded.activateScope(config: different)
        XCTAssertFalse(upgraded.hasRequestedDownloads)
    }

    @MainActor func testAccountScopeIsolatesCloudRequestsAndCovers() {
        let store = makeStore()
        let first = HttpSyncConfig(baseURL: "https://example.com", token: "test-first")
        let second = HttpSyncConfig(baseURL: "https://example.com", token: "test-second")
        store.activateScope(config: first)
        store.recordListed(syncId: "cloud", manifest: manifest, shelfName: nil)
        XCTAssertTrue(store.requestDownload(syncId: "cloud"))
        let originalGeneration = store.generation
        store.activateScope(config: second)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertFalse(store.hasRequestedDownloads)
        XCTAssertGreaterThan(store.generation, originalGeneration)
        store.activateScope(config: first)
        XCTAssertEqual(store.requestedSyncIds, ["cloud"])
    }

    @MainActor func testCatalogueOpensInItsAccountScopeBeforeAnySync() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-manga-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let config = HttpSyncConfig(baseURL: "https://example.com", token: "test-scope")
        let previous = HttpSyncCloudBooks(directory: directory)
        previous.activateScope(config: config)
        previous.recordListed(syncId: "cloud", manifest: manifest, shelfName: nil)
        XCTAssertTrue(previous.requestDownload(syncId: "cloud"))
        previous.markAwaitingBookmarkMap(syncId: "cloud")
        // A cold launch: the shelf loads before any sync or foreground activation.
        XCTAssertEqual(HttpSyncCloudBooks(directory: directory, scope: config).hiddenInstalledSyncIds, ["cloud"])
        XCTAssertTrue(HttpSyncCloudBooks(directory: directory).hiddenInstalledSyncIds.isEmpty, "only the scoped catalogue knows it")
    }

    @MainActor func testEachCellShowsWaitingDownloadingAndFinishingInTurn() {
        let store = makeStore()
        for id in ["first", "second"] {
            store.recordListed(syncId: id, manifest: manifest, shelfName: nil)
            XCTAssertEqual(store.downloadState(syncId: id), .available)
            XCTAssertTrue(store.requestDownload(syncId: id))
            XCTAssertEqual(store.downloadState(syncId: id), .queued, "a tap shows progress at once")
        }
        store.beginDownload(syncId: "first")
        XCTAssertEqual(store.downloadState(syncId: "first"), .downloading(0))
        XCTAssertEqual(store.downloadState(syncId: "second"), .queued, "only one manga transfers at a time")
        store.updateTransfer(HttpSyncTransferSample(key: "books/first/payload.zip", uploading: false, completed: 25, total: 100))
        XCTAssertEqual(store.downloadState(syncId: "first"), .downloading(0.25))
        XCTAssertEqual(CloudBookshelfView.caption(.downloading(0.25)), "Downloading… 25%")
        store.endTransfer(syncId: "first")
        XCTAssertEqual(store.downloadState(syncId: "first"), .finishing, "an unpacking archive is not still downloading")
        store.markAwaitingBookmarkMap(syncId: "first")
        XCTAssertEqual(store.downloadState(syncId: "first"), .finishing)
        store.failDownload(syncId: "second", message: "payload second: offline")
        XCTAssertEqual(store.downloadState(syncId: "second"), .failed("payload second: offline"))
        XCTAssertFalse(store.downloadState(syncId: "second").isActive)
    }

    @MainActor func testRevealReloadsTheShelfInTheSameTurnItLeavesNotDownloaded() {
        let store = makeStore()
        store.recordListed(syncId: "cloud", manifest: manifest, shelfName: nil)
        XCTAssertTrue(store.requestDownload(syncId: "cloud"))
        store.markAwaitingBookmarkMap(syncId: "cloud")
        var recordWhenShelfReloaded: HttpSyncCloudBookRecord?? = .none
        let observer = NotificationCenter.default.addObserver(forName: .hoshiLibraryChanged, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { recordWhenShelfReloaded = .some(store.record(syncId: "cloud")) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        store.reveal(["cloud"])
        // Delivered before reveal returns: no frame can show the manga in neither place.
        XCTAssertEqual(recordWhenShelfReloaded, .some(nil), "the shelf reloads once the record is gone, in the same call")
        recordWhenShelfReloaded = .none
        store.reveal(["cloud"])
        XCTAssertEqual(recordWhenShelfReloaded, .none, "nothing shown, no reload")
    }

    @MainActor func testOnlyTheArchiveInTransferCountsAsTransferring() {
        let store = makeStore()
        store.recordListed(syncId: "cloud", manifest: manifest, shelfName: nil)
        XCTAssertTrue(store.requestDownload(syncId: "cloud"))
        store.beginDownload(syncId: "cloud")
        XCTAssertEqual(store.transferringSyncId, "cloud")
        store.endTransfer(syncId: "other")
        XCTAssertEqual(store.transferringSyncId, "cloud")
        store.endTransfer(syncId: "cloud")
        XCTAssertNil(store.transferringSyncId, "an unpacked archive waiting for install is no longer transferring")
        XCTAssertNotNil(store.downloads["cloud"])
    }

    @MainActor func testCancellingOneWaitingDownloadKeepsTheOthers() {
        // The host app's foreground poll must not start a pass during this check.
        HttpSyncManager.shared.suspendPolling()
        let catalogue = HttpSyncCloudBooks.shared
        let ids: Set<String> = ["cancel-test-a", "cancel-test-b"]
        defer { catalogue.retain(syncIds: Set(catalogue.records.map(\.syncId)).subtracting(ids)) }
        for id in ids {
            catalogue.recordListed(syncId: id, manifest: manifest, shelfName: nil)
            XCTAssertTrue(catalogue.requestDownload(syncId: id))
        }
        XCTAssertFalse(HttpSyncManager.shared.isSyncing)
        HttpSyncManager.shared.cancelCloudBookDownload(syncId: "cancel-test-a")
        XCTAssertNil(catalogue.record(syncId: "cancel-test-a")?.downloadRequestedAt)
        XCTAssertNotNil(catalogue.record(syncId: "cancel-test-b")?.downloadRequestedAt, "another tapped manga still downloads")
    }

    @MainActor func testTransferProgressOnlyBelongsToRequestedMangaDownload() {
        let store = makeStore()
        store.recordListed(syncId: "cloud", manifest: manifest, shelfName: nil)
        _ = store.requestDownload(syncId: "cloud")
        store.updateTransfer(.init(key: "books/cloud/payload.zip", uploading: false, completed: 25, total: 100))
        XCTAssertEqual(store.downloads["cloud"], 0.25)
        store.updateTransfer(.init(key: "books/cloud/payload.zip", uploading: true, completed: 90, total: 100))
        XCTAssertEqual(store.downloads["cloud"], 0.25)
        store.withdrawRequests()
        store.updateTransfer(.init(key: "books/cloud/payload.zip", uploading: false, completed: 80, total: 100))
        XCTAssertNil(store.downloads["cloud"])
    }

    func testCoverThumbnailRejectsInvalidDataAndBoundsImageSize() throws {
        XCTAssertNil(HttpSyncCloudBooks.thumbnail(Data("invalid".utf8)))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2000, height: 1000))
        let input = renderer.jpegData(withCompressionQuality: 0.9) { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2000, height: 1000))
        }
        let image = try XCTUnwrap(UIImage(data: XCTUnwrap(HttpSyncCloudBooks.thumbnail(input))))
        XCTAssertEqual(image.size.width, 768)
        XCTAssertEqual(image.size.height, 384)
    }
}

nonisolated final class MokuroLinkDownloadTests: XCTestCase {
    private let direct = "https://library.example/mokuro-reader/Test%20Series/%E7%8C%AB%20%26%20%E6%9C%AC.cbz"
    private let encoded = "https%3A%2F%2Flibrary.example%2Fmokuro-reader%2FTest%2520Series%2F%25E7%258C%25AB%2520%2526%2520%25E6%259C%25AC.cbz&manifest=https%3A%2F%2Fother.invalid%2Fmanifest%3Fq%3D1&cover=猫.webp"

    func testEncodedReaderFragmentAndFullLinksResolveOnlyTheArchive() throws {
        for input in [direct, encoded, "  \(encoded)\n", "volume=\(encoded)", "https://reader.example/?volume=\(encoded)"] {
            let url = try MokuroLinkDownload.archiveURL(input)
            XCTAssertEqual(url.absoluteString, direct)
            XCTAssertEqual(url.lastPathComponent, "猫 & 本.cbz")
        }
    }

    func testRejectsUntrustedHostsCredentialsTraversalAndMetadataOnly() {
        for input in ["http://library.example/mokuro-reader/a.cbz", "https:///mokuro-reader/a.cbz", "https://library.example/a.cbz/",
                      "https://library.example@evil.invalid/mokuro-reader/a.cbz", "https://x@library.example/mokuro-reader/a.cbz",
                      "https://library.example:8888/mokuro-reader/a.cbz", "https://library.example/mokuro-reader/%2E%2E/a.cbz",
                      "https://library.example/mokuro-reader/a%2Fb.cbz", "https://library.example/mokuro-reader/a.exe",
                      "https://library.example/catalog/api/manifest?volume=demo", "file:///tmp/a.cbz", ""] {
            XCTAssertThrowsError(try MokuroLinkDownload.archiveURL(input))
        }
    }

    func testAFileOnAnySiteKeepsItsNameAndTheQueryItsSiteSigned() throws {
        for (input, address, name) in [
            ("https://files.example/a.cbz", "https://files.example/a.cbz", "a.cbz"),
            ("https://files.example/get//100%25%20%E7%8C%AB.ZIP?expires=9&key=a%2Fb#page", "https://files.example/get//100%25%20%E7%8C%AB.ZIP?expires=9&key=a%2Fb", "100% 猫.ZIP"),
            ("https://reader.example/?url=https%3A%2F%2Ffiles.example%2Fa.zip%3Fkey%3D1", "https://files.example/a.zip?key=1", "a.zip"),
        ] {
            let url = try MokuroLinkDownload.archiveURL(input)
            XCTAssertEqual(url.absoluteString, address)
            XCTAssertEqual(url.lastPathComponent, name)
        }
    }

    func testAnArchiveMayComeFromTheServerItsSiteRedirectsTo() async throws {
        for (name, arrives) in [("moved", true), ("moved-to-http", false), ("moved-to-password", false)] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MokuroLinkProtocol.self]
            do {
                let local = try await MokuroLinkDownload.fetch("https://library.example/\(name).cbz", configuration: config)
                XCTAssertTrue(arrives, name)
                XCTAssertEqual(local.lastPathComponent, name + ".cbz")
                XCTAssertEqual(try Data(contentsOf: local), NSDataAsset(name: "SeiunWelcome")?.data)
                MokuroLinkDownload.removeConsumedFile(local)
            } catch let failure as MokuroLinkDownload.Failure {
                XCTAssertFalse(arrives, name)
                guard case .badResponse = failure else { return XCTFail("\(name): \(failure)") }
            }
        }
    }

    @MainActor func testDownloadedArchiveImportsRealPagesAndCleansOnlyItsStagingFolder() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MokuroLinkProtocol.self]
        let local = try await MokuroLinkDownload.fetch(encoded, configuration: config)
        defer { MokuroLinkDownload.removeConsumedFile(local) }
        XCTAssertEqual(local.lastPathComponent, "猫 & 本.cbz")
        let books = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: books) }
        let imported = try await MokuroImportWorker.shared.importBundle(from: local, booksDirectory: books)
        let folder = try XCTUnwrap(imported.folder)
        let json = books.appendingPathComponent(folder).appendingPathComponent(FileNames.mokuro)
        MokuroLinkDownload.removeConsumedFile(local)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.deletingLastPathComponent().path))
        MokuroLinkDownload.removeConsumedFile(json)
        let manga = try JSONDecoder().decode(RawMokuro.self, from: Data(contentsOf: json))
        XCTAssertEqual(manga.pages.count, 3)
        XCTAssertTrue(manga.pages.allSatisfy { !$0.blocks.isEmpty })
    }

    private func fetchCatalog(_ scenario: String) async throws -> URL {
        // This mirrors a pasted reader fragment with an encoded URL and an encoded
        // query inside it. The book name has spaces, Japanese text and a literal '&'.
        let series = "Test%2520" + scenario
        let volume = "%25E7%258C%25AB%2520%2526%2520%25E6%259C%25AC"
        let input = "https%3A%2F%2Flibrary.example%2Fmokuro-reader%2F\(series)%2F\(volume).cbz" +
            "&manifest=https%3A%2F%2Flibrary.example%2Fcatalog%2Fapi%2Fmanifest%3Fseries%3D\(series)%26volume%3D\(volume)&cover=unused.webp"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MokuroCatalogProtocol.self]
        return try await MokuroLinkDownload.fetch(input, configuration: configuration)
    }

    @MainActor func testManifestTextImportsFromOutsideImageOnlyCBZWithoutAnOCROffer() async throws {
        let local = try await fetchCatalog("Good")
        defer { MokuroLinkDownload.removeConsumedFile(local) }
        let companion = try XCTUnwrap(MokuroLinkDownload.companion(for: local))
        XCTAssertEqual(companion.lastPathComponent, "猫 & 本.mokuro")
        let books = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: books) }
        let book = try await MokuroImportWorker.shared.importForShelf(from: local, booksDirectory: books, consent: {
            XCTFail("Supplied text must skip recognition")
            return .images
        }, progress: { _, _ in XCTFail("Recognition ran despite supplied text") })
        MokuroLinkDownload.removeConsumedFile(local)
        XCTAssertFalse(FileManager.default.fileExists(atPath: companion.path))
        let root = books.appendingPathComponent(try XCTUnwrap(book.folder))
        let page = try XCTUnwrap(MokuroBookParser.shared.parse(bookRoot: root).pages.first)
        XCTAssertEqual(page.imagePath, "images/0001.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(page.imagePath).path))
        XCTAssertEqual(page.textBoxes.first?.lines, ["猫と本"])
    }

    @MainActor func testMissingCatalogTextStillOffersLocalRecognition() async throws {
        for scenario in ["NoText", "MissingText", "NoManifest", "OtherKindOfManifest"] {
            let local = try await fetchCatalog(scenario)
            defer { MokuroLinkDownload.removeConsumedFile(local) }
            XCTAssertNil(MokuroLinkDownload.companion(for: local))
            let books = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: books) }
            var asked = false
            _ = try await MokuroImportWorker.shared.importForShelf(from: local, booksDirectory: books, consent: {
                asked = true
                return .images
            }, progress: { _, _ in })
            XCTAssertTrue(asked, scenario)
        }
    }

    func testUntrustedOrMismatchedCatalogResourcesCannotReachTheShelf() async throws {
        for scenario in ["OtherBook", "OtherStem", "Foreign", "BadHash", "MissingHash", "TooLarge", "WrongSize", "WrongArchiveSize", "ForeignResponse"] {
            do {
                let local = try await fetchCatalog(scenario)
                MokuroLinkDownload.removeConsumedFile(local)
                XCTFail("Accepted invalid catalog resource: \(scenario)")
            } catch let failure as MokuroLinkDownload.Failure {
                switch failure {
                case .invalidCompanion: XCTAssertNotEqual(scenario, "ForeignResponse")
                case .badResponse: XCTAssertEqual(scenario, "ForeignResponse")
                default: XCTFail("Unexpected failure for \(scenario): \(failure)")
                }
            }
        }
    }

    func testHTTPFailureHTMLAndOversizedResponsesNeverReachImporter() async throws {
        for name in ["missing", "html", "huge"] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MokuroLinkProtocol.self]
            do {
                let staged = try await MokuroLinkDownload.fetch("https://library.example/mokuro-reader/\(name).cbz", configuration: config)
                MokuroLinkDownload.removeConsumedFile(staged)
                XCTFail("Accepted invalid archive: \(name)")
            } catch let failure as MokuroLinkDownload.Failure {
                switch (name, failure) {
                case ("missing", .badResponse), ("html", .notArchive), ("huge", .tooLarge): break
                default: XCTFail("Unexpected result for \(name): \(failure)")
                }
            }
        }
    }
}

private nonisolated final class MokuroLinkProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, ["library.example", "storage.example"].contains(url.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let name = url.lastPathComponent
        let moved = ["moved.cbz": "https://storage.example/moved?signed=1", "moved-to-http.cbz": "http://storage.example/moved",
                     "moved-to-password.cbz": "https://user:password@storage.example/moved"]
        if let target = moved[name].flatMap(URL.init(string:)) {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let status = name == "missing.cbz" ? 404 : 200
        let headers = name == "huge.cbz" ? ["Content-Length": "2000000000"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        let body = ["猫 & 本.cbz", "moved"].contains(name) ? NSDataAsset(name: "SeiunWelcome")?.data : Data("<html>".utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// A real ZIP of one synthetic page, with the source text delivered by a separate request.
private nonisolated final class MokuroCatalogProtocol: URLProtocol, @unchecked Sendable {
    private static let volume = "猫 & 本"
    private static let text = Data("""
    {"version":"0.2.0","volume":"猫 & 本","pages":[{"img_path":"猫 & 本/0001.png","img_width":128,"img_height":256,
      "blocks":[{"box":[1,2,40,80],"vertical":false,"font_size":16,"lines":["猫と本"]}]}]}
    """.utf8)

    private static let archive: Data? = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(volume)
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try png?.write(to: folder.appendingPathComponent("0001.png"))
            var error: NSError?, bytes: Data?
            NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &error) {
                bytes = try? Data(contentsOf: $0)
            }
            return bytes
        } catch { return nil }
    }()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.host == "library.example", let archive = Self.archive else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        var status = 200
        var finalURL = url
        let body: Data
        if url.path == "/catalog/api/manifest" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            guard let series = items?.first(where: { $0.name == "series" })?.value,
                  items?.first(where: { $0.name == "volume" })?.value == Self.volume else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let scenario = String(series.dropFirst("Test ".count))
            let path = "/mokuro-reader/Test%20\(scenario)/%E7%8C%AB%20%26%20%E6%9C%AC"
            let archiveURL = scenario == "OtherBook" ? path + "-other.cbz" : path + ".cbz"
            let archiveSize = archive.count + (scenario == "WrongArchiveSize" ? 1 : 0)
            var catalog: [String: Any] = ["version": 1, "series": series, "volume": Self.volume,
                                          "archive": ["url": archiveURL, "size": archiveSize]]
            var ocr: [String: Any] = ["url": path + ".mokuro", "size": Self.text.count,
                                      "sha256": SHA256.hash(data: Self.text).map { String(format: "%02x", $0) }.joined()]
            switch scenario {
            case "OtherStem": ocr["url"] = path + "-other.mokuro"
            case "Foreign": ocr["url"] = "https://foreign.invalid" + path + ".mokuro"
            case "BadHash": ocr["sha256"] = String(repeating: "0", count: 64)
            case "MissingHash": ocr["sha256"] = nil
            case "TooLarge": ocr["size"] = 100_000_000
            case "WrongSize": ocr["size"] = Self.text.count + 1
            case "NoManifest": status = 404
            default: break
            }
            if scenario != "NoText" { catalog["ocr"] = ocr }
            body = scenario == "OtherKindOfManifest" ? Data(#"{"name":"Reader","icons":[]}"#.utf8)
                : (try? JSONSerialization.data(withJSONObject: catalog)) ?? Data()
        } else if url.lastPathComponent == Self.volume + ".mokuro" {
            let series = url.deletingLastPathComponent().lastPathComponent
            if series == "Test MissingText" { status = 404 }
            if series == "Test ForeignResponse" { finalURL = URL(string: "https://foreign.invalid/other.mokuro")! }
            body = Self.text
        } else if url.lastPathComponent == Self.volume + ".cbz" {
            body = archive
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: finalURL, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
