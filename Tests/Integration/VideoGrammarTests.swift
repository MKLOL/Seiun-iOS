// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import XCTest
import ViewerCore
@testable import Sui_Manga

nonisolated final class VideoGrammarTests: XCTestCase {
    private typealias Library = VideoGrammarNotes.Library
    private typealias Episode = VideoGrammarNotes.Episode
    private let source = Data("1\n00:00:01,000 --> 00:00:02,000\nサンプル\n".utf8)
    private let translation = "Sample\n| Key | Value |\n| --- | --- |\n| A | B |\nGrammar: test."
    private let config = HttpSyncConfig(baseURL: "https://library.invalid", token: "fictional-test-account")

    private func library(_ body: String = "## Example\n**Sample**", duplicate: Bool = false) throws -> Data {
        let lesson: [String: Any] = ["id": 42, "title": "Sample lesson", "markdown": body]
        return try JSONSerialization.data(withJSONObject: ["version": 1, "lessons": duplicate ? [lesson, lesson] : [lesson]],
                                          options: .sortedKeys)
    }

    private func episode(_ item: BookSyncVideo, library: Data, ids: [Int] = [42], key: String? = nil) throws -> Data {
        let refs = ids.map { ["id": $0, "note": "A note for this line."] as [String: Any] }
        return try JSONSerialization.data(withJSONObject: [
            "version": 1, "library": ContentHash.data(library),
            "japanese": item.japanese, "translated": item.translated,
            "lines": [key ?? VideoGrammarNotes.lineKey(translation): refs]
        ])
    }

    private func movie(_ name: String) -> BookSyncVideo {
        BookSyncVideo(id: ContentHash.text(name), title: name, container: "mp4", bytes: 10,
                      digest: ContentHash.text("file"), japanese: ContentHash.data(source),
                      translated: ContentHash.text("translation of " + name))
    }

    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "Subtitles")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try source.write(to: folder.appending(path: ContentHash.data(source) + ".srt"))
        return root
    }

    private func publish(_ item: BookSyncVideo, library: Data, kv: MemoryVideoKV) async throws {
        for (key, data) in [
            (item.key, try JSONEncoder().encode(item)),
            (Episode.key(item.translated), try episode(item, library: library)),
            (Library.key(ContentHash.data(library)), library)
        ] {
            _ = try await kv.put(key: key, contentType: "application/json", body: data)
        }
    }

    func testMatchesFullRawSubtitleIncludingTableAndPreservesLineContext() async throws {
        let track = try SubtitleTrack(data: source, filename: "test.srt")
        let srt = PretranslatedSRT.render(source: track, translations: [track.cues[0].id: translation])
        let cue = try XCTUnwrap(PretranslatedSRT.parse(Data(srt.utf8), source: track, exported: true).first)
        let item = movie("one"), bytes = try library()
        let payload = try Episode(episode(item, library: bytes), japanese: item.japanese, translated: item.translated)
        let articles = try Library(bytes, digest: ContentHash.data(bytes))
        let notes = try VideoGrammarNotes(payload, library: articles)
        let hits = await notes.matches(translation: cue.translation, source: cue.cue.text)
        XCTAssertEqual(hits.map(\.id), [42])
        XCTAssertEqual(hits.first?.source, "サンプル")
        XCTAssertEqual(hits.first?.note, "A note for this line.")
        let edited = await notes.matches(translation: translation + " Changed.", source: cue.cue.text)
        XCTAssertTrue(edited.isEmpty)
        XCTAssertEqual(VideoGrammarNotes.lineKey("e\u{301} \n\t\r　AB"), ContentHash.text("éAB"))
        XCTAssertNotEqual(VideoGrammarNotes.lineKey("é\u{a0}AB"), ContentHash.text("éAB"))
    }

    func testRejectsBrokenReferencesWrongEpisodeAndUntrustedLibraryContent() throws {
        let item = movie("one"), bytes = try library()
        let articles = try Library(bytes, digest: ContentHash.data(bytes))
        func notes(_ ids: [Int], _ key: String? = nil) throws -> VideoGrammarNotes {
            let data = try episode(item, library: bytes, ids: ids, key: key)
            return try VideoGrammarNotes(Episode(data, japanese: item.japanese, translated: item.translated), library: articles)
        }
        XCTAssertThrowsError(try notes([43]))
        XCTAssertThrowsError(try notes([42, 42]))
        XCTAssertThrowsError(try notes([42], "../escape"))
        XCTAssertThrowsError(try notes([42, 43, 44, 45]))
        let payload = try episode(item, library: bytes)
        XCTAssertThrowsError(try Episode(payload, japanese: item.digest, translated: item.translated))
        XCTAssertThrowsError(try Episode(payload, japanese: item.japanese, translated: item.digest))
        XCTAssertThrowsError(try Library(bytes, digest: item.digest))
        for bad in [try library(duplicate: true), try library("![a](remote)"), try library("[x](https://example.invalid)"),
                    try library("a < b"), try library(String(repeating: "a", count: 48_001))] {
            XCTAssertThrowsError(try Library(bad, digest: ContentHash.data(bad)))
        }
    }

    func testConcurrentEpisodesDownloadOneLibraryAndReuseItOfflineForTheRightAccount() async throws {
        let kv = MemoryVideoKV(), root = try root(), cache = VideoGrammarCache(root: root, current: { _ in true })
        let first = movie("one"), second = movie("two"), bytes = try library()
        for item in [first, second] { try await publish(item, library: bytes, kv: kv) }
        let config = self.config
        async let a = cache.refresh(config, movieID: first.id, fingerprint: first.japanese, entry: first, client: kv)
        async let b = cache.refresh(config, movieID: second.id, fingerprint: second.japanese, entry: second, client: kv)
        let results = await [a, b]
        XCTAssertTrue(results.allSatisfy { $0 != nil })
        let reads = await kv.readKeys
        XCTAssertEqual(reads.count, 3)
        XCTAssertEqual(reads.filter { $0 == Library.key(ContentHash.data(bytes)) }.count, 1)

        let restarted = VideoGrammarCache(root: root, current: { _ in true })
        for item in [first, second] {
            let offline = await restarted.cached(config, movieID: item.id, fingerprint: item.japanese)
            XCTAssertNotNil(offline)
        }
        let other = HttpSyncConfig(baseURL: config.baseURL, token: "another-test-account")
        let wrongUser = await restarted.cached(other, movieID: first.id, fingerprint: first.japanese)
        let wrongTrack = await restarted.cached(config, movieID: first.id, fingerprint: first.digest)
        XCTAssertNil(wrongUser)
        XCTAssertNil(wrongTrack)
        let third = movie("three")
        try await publish(third, library: bytes, kv: kv)
        let thirdNotes = await restarted.refresh(config, movieID: third.id, fingerprint: third.japanese, entry: third, client: kv)
        XCTAssertNotNil(thirdNotes)
        let allReads = await kv.readKeys
        XCTAssertEqual(allReads.count, 4)
    }

    func testOldInstallNeedsOnlyMetadataAndNotesAndKeepsGoodCopyAfterFailure() async throws {
        let kv = MemoryVideoKV(), root = try root(), cache = VideoGrammarCache(root: root, current: { _ in true })
        let item = movie("one"), bytes = try library()
        try await publish(item, library: bytes, kv: kv)
        for _ in 0..<5 {
            let result = await cache.refresh(config, movieID: item.id, fingerprint: item.japanese, client: kv)
            XCTAssertNotNil(result)
        }
        let reads = await kv.readKeys
        XCTAssertEqual(reads, [item.key, Episode.key(item.translated), Library.key(ContentHash.data(bytes))])
        _ = try await kv.put(key: Episode.key(item.translated), contentType: "", body: Data("broken".utf8))
        let restarted = VideoGrammarCache(root: root, current: { _ in true })
        let recovered = await restarted.refresh(config, movieID: item.id, fingerprint: item.japanese, client: kv)
        XCTAssertNotNil(recovered)
        let downloaded = await kv.downloadKeys
        XCTAssertTrue(downloaded.isEmpty)
    }

    func testUnavailableOptionalNotesDoNotRetryEachTimeALineIsOpened() async throws {
        let kv = MemoryVideoKV(), cache = VideoGrammarCache(root: try root(), current: { _ in true }), item = movie("one")
        for _ in 0..<5 {
            let result = await cache.refresh(config, movieID: item.id, fingerprint: item.japanese, client: kv)
            XCTAssertNil(result)
        }
        let reads = await kv.readKeys
        XCTAssertEqual(reads, [item.key])
    }

    func testWrongSourceAndInactiveAccountNeverFetchLessonContent() async throws {
        let kv = MemoryVideoKV(), root = try root(), item = movie("one")
        let other = VideoGrammarCache(root: root, current: { _ in false })
        let inactive = await other.refresh(config, movieID: item.id, fingerprint: item.japanese, entry: item, client: kv)
        XCTAssertNil(inactive)
        let cache = VideoGrammarCache(root: root, current: { _ in true })
        try Data("Changed.".utf8).write(to: root.appending(path: "Subtitles/\(item.japanese).srt"))
        let mismatch = await cache.refresh(config, movieID: item.id, fingerprint: item.japanese, entry: item, client: kv)
        XCTAssertNil(mismatch)
        let reads = await kv.readKeys
        XCTAssertTrue(reads.isEmpty)
    }

    @MainActor func testOfflineLinksLayOutAndLongLessonScrollsAtAccessibilitySize() async throws {
        let kv = MemoryVideoKV(), root = try root(), item = movie("one")
        let config = self.config
        let cache = VideoGrammarCache(root: root, current: { _ in true })
        let longArticle = String(repeating: "## Sample heading\n\nA **sample** paragraph.\n\n", count: 16)
        try await publish(item, library: library(longArticle), kv: kv)
        let downloaded = await cache.refresh(config, movieID: item.id, fingerprint: item.japanese, entry: item, client: kv)
        let matches = await downloaded?.matches(translation: translation, source: "サンプル")
        let match = try XCTUnwrap(matches?.first)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.isHidden = false
        defer { window.isHidden = true }
        let links = VideoGrammarLinks(cache: cache, movieID: item.id, fingerprint: item.japanese,
                                      source: match.source, translation: translation, refresh: false,
                                      selected: .constant(nil), session: { config })
        let list = UIHostingController(rootView: links)
        parent.addChild(list)
        parent.view.addSubview(list.view)
        list.didMove(toParent: parent)
        list.view.frame = CGRect(x: 0, y: 0, width: 320, height: 360)
        let available = CGSize(width: 320, height: 360)
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(40))
            if list.sizeThatFits(in: available).height >= 44 { break }
        }
        XCTAssertGreaterThanOrEqual(list.sizeThatFits(in: available).height, 44)
        let lesson = UIHostingController(rootView: VideoGrammarLesson(match: match).dynamicTypeSize(.accessibility1))
        parent.present(lesson, animated: false)
        func scroll(_ view: UIView) -> UIScrollView? {
            if let container = view as? UIScrollView, container.contentSize.height > container.bounds.height { return container }
            for item in view.subviews {
                if let container = scroll(item) { return container }
            }
            return nil
        }
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(40))
            if scroll(lesson.view) != nil { break }
        }
        let container = try XCTUnwrap(scroll(lesson.view))
        XCTAssertGreaterThan(container.contentSize.height, container.bounds.height)
        parent.dismiss(animated: false)
    }
}
