// SPDX-License-Identifier: GPL-3.0-or-later
import ImageIO
import UIKit
import XCTest
@testable import Sui_Manga

nonisolated final class VideoShowArtworkTests: XCTestCase {
    @MainActor private func poster() throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 600, height: 1200)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.cyan.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let bytes = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil))
        let fields = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFImageDescription: "private caption"]]
        CGImageDestinationAddImage(encoder, try XCTUnwrap(image.cgImage), fields as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        return bytes as Data
    }

    @MainActor func testSearchingAnEpisodeShowsOnlyMatchingRowsAndClearingRestoresTheShelf() {
        let videos = [
            LocalMovie(id: "1", title: "海へ", bookmark: Data(), addedAt: .now, show: "Field Notes", episode: 1),
            LocalMovie(id: "2", title: "山へ", bookmark: Data(), addedAt: .now, show: "Field Notes", episode: 2),
            LocalMovie(id: "3", title: "山の朝", bookmark: Data(), addedAt: .now, show: "")
        ]
        func hits(_ query: String) -> [String] { VideoLibraryView.results(videos, matching: query).map(\.id) }
        XCTAssertEqual(hits(" 海へ "), ["1"])
        XCTAssertEqual(hits("Episode 2"), ["2"])
        XCTAssertEqual(hits("notes"), ["1", "2"])
        XCTAssertEqual(hits("山"), ["2", "3"])
        XCTAssertEqual(hits("missing"), [])
        XCTAssertEqual(hits("   "), ["3"])
        XCTAssertEqual(hits(""), ["3"])
    }

    @MainActor func testAliasesShareOneSanitizedOfflineChoiceAndExplicitUpload() async throws {
        let session = ArtworkSession()
        defer { session.cleanUp() }
        let shows = VideoShowGroup.group(["CAFÉ", "Cafe\u{301}"].enumerated().map { index, name in
            LocalMovie(id: "\(index)", title: name, bookmark: Data(), addedAt: Date(), show: name, episode: index + 1)
        })
        XCTAssertEqual(shows.count, 1)
        let id = try XCTUnwrap(shows.first?.id)
        let key = "videos/v1/artwork/850f7dc43910ff890f8879c0ed26fe697c93a067ad93a7d50f466a7028a9bf4e/cover.jpg"
        XCTAssertEqual(VideoShowArtwork.key(for: id), key)
        XCTAssertTrue(key.split(separator: "/").allSatisfy { $0.utf8.count <= 64 })
        XCTAssertNil(BookSyncVideo.indexID(key))
        let original = try poster()
        let marker = Data("private caption".utf8)
        XCTAssertNotNil(original.range(of: marker))
        let file = try session.save(original)
        let art = session.open()
        try await art.choose(file, for: "CAFÉ")
        XCTAssertTrue(art.hasLocal(id))
        XCTAssertEqual(art.image(for: "Cafe\u{301}")?.cgImage?.height, 768)
        try FileManager.default.removeItem(at: file)
        let reopened = session.open()
        await reopened.load(id, remote: true)
        XCTAssertTrue(reopened.hasLocal("CAFÉ"))
        XCTAssertNotNil(reopened.image(for: id))
        let before = await session.server.actions
        XCTAssertEqual(before, [])
        try await reopened.upload("Cafe\u{301}")
        let after = await session.server.actions
        XCTAssertEqual(after, ["PUT image/jpeg " + key])
        let stored = await session.server.body
        let jpeg = try XCTUnwrap(stored)
        XCTAssertEqual(jpeg.prefix(2), Data([0xff, 0xd8]))
        XCTAssertNil(jpeg.range(of: marker))
        XCTAssertEqual(UIImage(data: jpeg)?.cgImage?.height, 768)
        try reopened.removeLocal(id)
        XCTAssertFalse(reopened.hasLocal(id))
        XCTAssertNotNil(reopened.image(for: id))
        session.config = nil
        XCTAssertNil(reopened.image(for: id))
    }

    @MainActor func testRemoteImageSurvivesRelaunchOfflineAndDamagedReplacement() async throws {
        let session = ArtworkSession()
        defer { session.cleanUp() }
        let first = session.open()
        await session.server.serve(try poster())
        await first.load("Show", remote: true)
        XCTAssertNotNil(first.image(for: "Show"))
        let art = session.open()
        await art.load("show", remote: false)
        XCTAssertNotNil(art.image(for: "Show"))
        XCTAssertFalse(art.hasLocal("show"))
        do {
            try await art.upload("Show")
            XCTFail("A downloaded cache entry is never a local choice.")
        } catch is HttpSyncError { }
        let actions = await session.server.actions
        XCTAssertEqual(actions, ["GET " + VideoShowArtwork.key(for: "show")])
        for bytes in [Data("broken".utf8), Data(repeating: 1, count: 2 * 1024 * 1024 + 1)] {
            await session.server.serve(bytes)
            await art.load("show", remote: true)
            XCTAssertNotNil(art.image(for: "show"))
        }
        await session.server.serve(nil)
        await art.load("show", remote: true)
        XCTAssertNil(art.image(for: "show"))
        let reopened = session.open()
        await reopened.load("show", remote: false)
        XCTAssertNil(reopened.image(for: "show"))
    }

    @MainActor func testVisibleCoversSurviveEvictionButRespectRemovalsAndAccountChanges() async throws {
        let session = ArtworkSession()
        defer { session.cleanUp() }
        let images = NSCache<NSURL, UIImage>()
        let art = session.open(images: images)
        let bytes = try poster()
        await session.server.serve(bytes)
        await art.load("Show", remote: true)
        let remote = try XCTUnwrap(art.image(for: "Show"))
        try await art.choose(session.save(bytes), for: "Show")
        let picked = try XCTUnwrap(art.image(for: "Show"))
        // Simulate a synchronous cache purge while the on-screen tiles still own
        // their UIImages. An unrelated redraw must not replace either with a folder.
        images.removeAllObjects()
        XCTAssertTrue(art.image(for: "Show") === picked)
        try art.removeLocal("Show")
        XCTAssertTrue(art.image(for: "Show") === remote)
        session.config = ArtworkSession.account("B", generation: 2)
        XCTAssertNil(art.image(for: "Show"))
        session.config = ArtworkSession.account("A", generation: 3)
        XCTAssertTrue(art.image(for: "Show") === remote)
        await session.server.serve(nil)
        await art.load("Show", remote: true)
        withExtendedLifetime((picked, remote)) {
            XCTAssertNil(art.image(for: "Show"))
        }
        let reopened = session.open()
        await reopened.load("Show", remote: false)
        XCTAssertNil(reopened.image(for: "Show"))
    }

    @MainActor func testExplicitRefreshRechecksMissingAndDeletedArtworkImmediately() async throws {
        let session = ArtworkSession()
        defer { session.cleanUp() }
        let art = session.open()
        await art.load("Show", remote: true)
        await session.server.serve(try poster())
        await art.load("Show", remote: true)
        XCTAssertNil(art.image(for: "Show"), "Automatic redraws should respect the short-lived negative cache.")
        let previous = art.refreshID
        art.refresh()
        XCTAssertNotEqual(art.refreshID, previous)
        await art.load("Show", remote: true)
        XCTAssertNotNil(art.image(for: "Show"))
        await session.server.serve(nil)
        art.refresh()
        await art.load("Show", remote: true)
        XCTAssertNil(art.image(for: "Show"))
        let actions = await session.server.actions
        XCTAssertEqual(actions, Array(repeating: "GET " + VideoShowArtwork.key(for: "Show"), count: 3))
    }

    @MainActor func testExplicitRefreshDiscardsOlderInFlightResponse() async throws {
        let session = ArtworkSession()
        defer { session.cleanUp() }
        let art = session.open()
        await session.server.serve(try poster())
        await session.server.onGet { art.refresh() }
        await art.load("Show", remote: true)
        XCTAssertNil(art.image(for: "Show"))
        await art.load("Show", remote: true)
        XCTAssertNotNil(art.image(for: "Show"))
    }

    @MainActor func testNoPosterOrUngroupedVideoAndDuplicateLoadsAreHarmless() async throws {
        let session = ArtworkSession()
        defer { session.cleanUp() }
        let art = session.open()
        await art.load("", remote: true)
        await art.load("Show", remote: false)
        async let first: Void = art.load("Show", remote: true)
        async let second: Void = art.load("SHOW", remote: true)
        _ = await (first, second)
        XCTAssertNil(art.image(for: "Show"))
        let actions = await session.server.actions
        XCTAssertEqual(actions, ["GET " + VideoShowArtwork.key(for: "Show")])
    }

    @MainActor func testExistingLocalShowsGetPublishedArtworkWithoutSendingPrivateTitles() async throws {
        let session = ArtworkSession()
        defer { session.cleanUp() }
        let art = session.open()
        await session.server.serve(try poster())
        await art.loadPublished(for: ["My private movie", "Show"])
        XCTAssertNotNil(art.image(for: "Show"))
        XCTAssertNil(art.image(for: "My private movie"))
        let actions = await session.server.actions
        XCTAssertEqual(actions, ["LIST videos/v1/artwork/", "GET " + VideoShowArtwork.key(for: "Show")])
    }

    @MainActor func testAccountSwitchAndReconnectDuringGetDiscardStaleResults() async throws {
        let session = ArtworkSession()
        defer { session.cleanUp() }
        let art = session.open()
        await session.server.serve(try poster())
        await session.server.onGet { session.config = ArtworkSession.account("A", generation: 2) }
        await art.load("show", remote: true)
        XCTAssertNil(art.image(for: "show"))
        await art.load("show", remote: false)
        XCTAssertNil(art.image(for: "show"))
        await art.load("show", remote: true)
        XCTAssertNotNil(art.image(for: "show"))
        session.config = ArtworkSession.account("B", generation: 3)
        XCTAssertNil(art.image(for: "show"))
        await art.load("show", remote: false)
        XCTAssertNil(art.image(for: "show"))
        await session.server.onGet { session.config = nil }
        await art.load("show", remote: true)
        session.config = ArtworkSession.account("B", generation: 4)
        let reopened = session.open()
        await reopened.load("show", remote: false)
        XCTAssertNil(reopened.image(for: "show"))
    }

    @MainActor func testInvalidReplacementPreservesLocalChoiceWithoutAnyConnection() async throws {
        let session = ArtworkSession()
        defer { session.cleanUp() }
        session.config = nil
        let art = session.open()
        try await art.choose(session.save(try poster()), for: "Show")
        let old = try XCTUnwrap(art.image(for: "Show"))
        let bad = try session.save(Data("not an image".utf8))
        do {
            try await art.choose(bad, for: "Show")
            XCTFail("The invalid file should be rejected.")
        } catch is HttpSyncError { }
        XCTAssertTrue(art.image(for: "Show") === old)
        let reopened = session.open()
        await reopened.load("Show", remote: true)
        XCTAssertTrue(reopened.hasLocal("Show"))
        try reopened.removeLocal("Show")
        XCTAssertNil(reopened.image(for: "Show"))
        let actions = await session.server.actions
        XCTAssertEqual(actions, [])
    }
}

@MainActor private final class ArtworkSession {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let server = ArtworkServer()
    var config: HttpSyncConfig? = ArtworkSession.account("A", generation: 1)

    static func account(_ token: String, generation: UInt64) -> HttpSyncConfig {
        .init(baseURL: "https://artwork.invalid", token: token, generation: generation)
    }

    func open(images: NSCache<NSURL, UIImage> = NSCache()) -> VideoShowArtwork {
        VideoShowArtwork(root: root, images: images, currentConfig: { self.config }, transport: { _ in self.server })
    }

    func save(_ data: Data) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("poster.jpg")
        try data.write(to: file)
        return file
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

private actor ArtworkServer: HttpSyncKvTransport {
    private(set) var body: Data?
    private(set) var actions = [String]()
    private var hook: (@MainActor @Sendable () -> Void)?

    func onGet(_ action: @escaping @MainActor @Sendable () -> Void) { hook = action }
    func serve(_ body: Data?) { self.body = body }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        actions.append("GET " + key)
        let action = hook
        hook = nil
        await action?()
        return body.map { .init(body: $0, contentType: "image/jpeg", lastModified: "", etag: "") }
    }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        actions.append("PUT \(contentType) " + key)
        self.body = body
        return .init(key: key, lastModified: "", size: body.count)
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        throw URLError(.unsupportedURL)
    }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList {
        actions.append("LIST " + (prefix ?? ""))
        return .init(keys: [.init(key: VideoShowArtwork.key(for: "Show"), lastModified: "", size: body?.count)])
    }
    func delete(key: String) async throws { actions.append("DELETE " + key) }
}
