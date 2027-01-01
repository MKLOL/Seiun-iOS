// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import Textual
import XCTest
import ViewerCore
@testable import Sui_Manga

nonisolated final class VideoGrammarTests: XCTestCase {
    private func subject(_ item: BookSyncVideo) -> VideoGrammarCache.Subject {
        .video(movieID: item.id, fingerprint: item.japanese,
               revision: .init(account: config.account, entry: item, verifiedFingerprint: item.japanese))
    }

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
        let config = self.config, subjectA = subject(first), subjectB = subject(second)
        async let a = cache.refresh(config, for: subjectA, client: kv)
        async let b = cache.refresh(config, for: subjectB, client: kv)
        let results = await [a, b]
        XCTAssertTrue(results.allSatisfy { $0 != nil })
        let reads = await kv.readKeys
        XCTAssertEqual(reads.count, 3)
        XCTAssertEqual(reads.filter { $0 == Library.key(ContentHash.data(bytes)) }.count, 1)

        let restarted = VideoGrammarCache(root: root, current: { _ in true })
        for item in [first, second] {
            let offline = await restarted.cached(config, for: subject(item))
            XCTAssertNotNil(offline)
        }
        let other = HttpSyncConfig(baseURL: config.baseURL, token: "another-test-account")
        let wrongUser = await restarted.cached(other, for: subject(first))
        let wrongTrack = await restarted.cached(config, for: .video(movieID: first.id, fingerprint: first.digest, revision: .init(account: config.account, entry: first)))
        XCTAssertNil(wrongUser)
        XCTAssertNil(wrongTrack)
        let third = movie("three")
        try await publish(third, library: bytes, kv: kv)
        let thirdNotes = await restarted.refresh(config, for: subject(third), client: kv)
        XCTAssertNotNil(thirdNotes)
        let allReads = await kv.readKeys
        XCTAssertEqual(allReads.count, 4)
    }

    func testOldInstallNeedsOnlyMetadataAndNotesAndKeepsGoodCopyAfterFailure() async throws {
        let kv = MemoryVideoKV(), root = try root(), cache = VideoGrammarCache(root: root, current: { _ in true })
        let item = movie("one"), bytes = try library()
        try await publish(item, library: bytes, kv: kv)
        for _ in 0..<5 {
            let result = await cache.refresh(config, for: .video(movieID: item.id, fingerprint: item.japanese), client: kv)
            XCTAssertNotNil(result)
        }
        let reads = await kv.readKeys
        XCTAssertEqual(reads, [item.key, Episode.key(item.translated), Library.key(ContentHash.data(bytes))])
        _ = try await kv.put(key: Episode.key(item.translated), contentType: "", body: Data("broken".utf8))
        let restarted = VideoGrammarCache(root: root, current: { _ in true })
        let recovered = await restarted.refresh(config, for: .video(movieID: item.id, fingerprint: item.japanese), client: kv)
        XCTAssertNotNil(recovered)
        let downloaded = await kv.downloadKeys
        XCTAssertTrue(downloaded.isEmpty)
    }

    @MainActor func testManualAndRecoveredSubtitleNamesAreNotEvidenceOfCatalogueMembership() async throws {
        let root = try root(), kv = MemoryVideoKV()
        let file = root.appending(path: "Offline.mp4"), sub = root.appending(path: "Offline.ja.srt")
        let media = Data([1, 2, 3])
        try media.write(to: file)
        try source.write(to: sub)
        let store = VideoLibraryStore(directory: root)
        let imported = await store.importURLs([file, sub])
        // importURLs can return the movie value from before the companion was attached.
        let manual = try XCTUnwrap(store.movies.first { $0.id == imported?.id })
        let fingerprint = try XCTUnwrap(store.track(for: manual)).fingerprint
        XCTAssertEqual(manual.subtitleName, "Offline.ja.srt")
        let cache = VideoGrammarCache(root: root, current: { _ in true })
        let request = store.grammarSubject(movieID: manual.id, fingerprint: fingerprint)
        let missing = await cache.refresh(config, for: request, client: kv)
        XCTAssertNil(missing)
        let reads = await kv.readKeys
        XCTAssertTrue(reads.isEmpty, "A manual import must not disclose its ID to the server")

        // Recover the media and subtitle association from a partial library snapshot.
        let snapshot = root.appending(path: "library.json")
        var partial = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: snapshot)) as? [String: Any])
        partial.removeValue(forKey: "movies")
        try JSONSerialization.data(withJSONObject: partial).write(to: snapshot)
        let restored = VideoLibraryStore(directory: root)
        let recovered = try XCTUnwrap(restored.movies.first)
        XCTAssertEqual(recovered.subtitleName, fingerprint + ".srt")
        let entry = BookSyncVideo(id: recovered.id, title: "Sample", container: "mp4", bytes: media.count,
                                  digest: ContentHash.data(media), japanese: ContentHash.data(source),
                                  translated: ContentHash.text("translation"))
        try await publish(entry, library: library(), kv: kv)
        let restarted = VideoGrammarCache(root: root, current: { _ in true })
        let subject = restored.grammarSubject(movieID: recovered.id, fingerprint: fingerprint)
        let notes = await restarted.refresh(config, for: subject, client: kv)
        let restoredLinks = await notes?.matches(translation: translation, source: "サンプル")
        XCTAssertEqual(restoredLinks?.map(\.id), [42])
    }

    func testUnavailableOptionalNotesDoNotRetryEachTimeALineIsOpened() async throws {
        let kv = MemoryVideoKV(), cache = VideoGrammarCache(root: try root(), current: { _ in true }), item = movie("one")
        _ = try await kv.put(key: item.key, contentType: "application/json", body: try JSONEncoder().encode(item))
        for _ in 0..<5 {
            let result = await cache.refresh(config, for: .video(movieID: item.id, fingerprint: item.japanese), client: kv)
            XCTAssertNil(result)
        }
        let reads = await kv.readKeys
        XCTAssertEqual(reads, [item.key, Episode.key(item.translated)])
    }

    func testWrongSourceAndInactiveAccountNeverFetchLessonContent() async throws {
        let kv = MemoryVideoKV(), root = try root(), item = movie("one")
        let other = VideoGrammarCache(root: root, current: { _ in false })
        let inactive = await other.refresh(config, for: subject(item), client: kv)
        XCTAssertNil(inactive)
        let cache = VideoGrammarCache(root: root, current: { _ in true })
        try Data("Changed.".utf8).write(to: root.appending(path: "Subtitles/\(item.japanese).srt"))
        let mismatch = await cache.refresh(config, for: subject(item), client: kv)
        XCTAssertNil(mismatch)
        let reads = await kv.readKeys
        XCTAssertTrue(reads.isEmpty)
    }

    private func manga(_ syncID: String, library: Data, reply: String, ids: [Int] = [42]) throws -> Data {
        let refs = ids.map { ["id": $0, "note": "Example in this bubble."] as [String: Any] }
        return try JSONSerialization.data(withJSONObject: [
            "version": 1, "library": ContentHash.data(library), "syncId": syncID,
            "lines": [VideoGrammarNotes.lineKey(reply): refs]
        ])
    }

    #if SEIUN_MAC_BUILD
    private func writeBundle(_ records: [[String: Any]], at path: String, root: URL, library: Data) throws {
        let file = root.appending(path: path + ".plist")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try library.write(to: root.appending(path: "lessons.json"))
        try PropertyListSerialization.data(fromPropertyList: records, format: .binary, options: 0).write(to: file)
    }

    func testMacGrammarMatchesManualImportsAndAlternateTranslationsWithoutSync() async throws {
        let a = movie("original"), b = movie("revised"), root = try root(), bytes = try library()
        let revised = translation + " New translation."
        try writeBundle([
            ["japanese": b.japanese, "translated": b.translated,
             "data": try episode(b, library: bytes, key: VideoGrammarNotes.lineKey(revised))],
            ["japanese": a.japanese, "translated": a.translated, "data": try episode(a, library: bytes)]
        ], at: "video/" + a.japanese, root: root, library: bytes)
        let bundled = MacStudyGrammar(folder: root)
        for text in [translation, revised] {
            let hits = await bundled.matches(for: .video(movieID: ContentHash.text("other container"),
                                                          fingerprint: SubtitleTrack.fingerprint(source)),
                                             translation: text, source: "Example")
            XCTAssertEqual(hits.map(\.id), [42])
            XCTAssertEqual(hits.first?.source, "Example")
        }
        let changed = await bundled.matches(for: subject(a), translation: "Edited", source: "Example")
        let other = await bundled.matches(for: .video(movieID: a.id, fingerprint: a.digest),
                                          translation: translation, source: "Example")
        XCTAssertTrue(changed.isEmpty)
        XCTAssertTrue(other.isEmpty)
    }

    func testMacGrammarValidatesVolumeAndRejectsDamagedLibrary() async throws {
        let root = try root(), bytes = try library(), volume = "book_02"
        let record = try manga(volume, library: bytes, reply: translation)
        for id in [volume, "book_01"] {
            try writeBundle([["data": record]], at: "manga/" + ContentHash.text(id), root: root, library: bytes)
        }
        let bundled = MacStudyGrammar(folder: root)
        let hits = await bundled.matches(for: .manga(syncID: volume), translation: translation, source: "Example")
        let other = await bundled.matches(for: .manga(syncID: "book_01"), translation: translation, source: "Example")
        XCTAssertEqual(hits.map(\.id), [42])
        XCTAssertTrue(other.isEmpty)
        try Data().write(to: root.appending(path: "lessons.json"))
        let reopened = MacStudyGrammar(folder: root)
        let broken = await reopened.matches(for: .manga(syncID: volume), translation: translation, source: "Example")
        XCTAssertTrue(broken.isEmpty)
        XCTAssertFalse(MacStudyGrammar(folder: root.appending(path: "absent")).available)
    }
    #endif

    func testMangaMatchesFullPretranslationSharesVideoLibraryAndStaysOffline() async throws {
        let kv = MemoryVideoKV(), root = try root(), cache = VideoGrammarCache(root: root, current: { _ in true })
        let config = self.config
        let item = movie("one"), bytes = try library(), syncID = "book_02"
        let bubble = Pretranslation(bubbleText: "サンプル", translation: "Sample.", explanation: "Example.", model: "local")
        let reply = bubble.markdownResponse
        let volume = VideoGrammarCache.Subject.manga(syncID: syncID), video = subject(item)
        let key = Episode.mangaKey(syncID)
        XCTAssertEqual(key, "study/grammar/manga/v1/book_02/notes.json")
        try await publish(item, library: bytes, kv: kv)
        _ = try await kv.put(key: key, contentType: "application/json", body: try manga(syncID, library: bytes, reply: reply))
        async let prefetch = cache.refresh(config, for: volume, client: kv)
        async let tap = cache.refresh(config, for: volume, client: kv)
        async let playback = cache.refresh(config, for: video, client: kv)
        let results = await [prefetch, tap, playback]
        XCTAssertTrue(results.allSatisfy { $0 != nil })
        let reads = await kv.readKeys
        XCTAssertEqual(reads.count, 3)
        XCTAssertEqual(reads.filter { $0 == key }.count, 1)
        XCTAssertEqual(reads.filter { $0 == Library.key(ContentHash.data(bytes)) }.count, 1)
        let other = HttpSyncConfig(baseURL: config.baseURL, token: "unrelated")
        let restarted = VideoGrammarCache(root: root, current: { _ in true })
        let wrongUser = await restarted.cached(other, for: volume)
        let wrongBook = await restarted.cached(config, for: .manga(syncID: "book_01"))
        XCTAssertNil(wrongUser)
        XCTAssertNil(wrongBook)
        let saved = await restarted.cached(config, for: volume)
        let hits = await saved?.matches(translation: reply, source: bubble.bubbleText)
        XCTAssertEqual(hits?.map(\.id), [42])
        XCTAssertEqual(hits?.first?.source, bubble.bubbleText)
        XCTAssertEqual(hits?.first?.note, "Example in this bubble.")
        let partial = await saved?.matches(translation: bubble.translation, source: bubble.bubbleText)
        XCTAssertEqual(partial?.count, 0)
        _ = try await kv.put(key: key, contentType: "application/json", body: try manga("book_01", library: bytes, reply: reply))
        let fallback = await restarted.refresh(config, for: volume, client: kv)
        let stillAvailable = await fallback?.matches(translation: reply, source: bubble.bubbleText)
        XCTAssertEqual(stillAvailable?.map(\.id), [42])
    }

    func testAccountSwitchDoesNotSendMangaTitleToAnotherLibrary() async throws {
        let root = try root(), kv = MemoryVideoKV(), other = MemoryVideoKV()
        let cache = VideoGrammarCache(root: root, current: { _ in true })
        let id = "private_title", volume = VideoGrammarCache.Subject.manga(syncID: id)
        let bytes = try library(), key = Episode.mangaKey(id)
        _ = try await kv.put(key: key, contentType: "application/json",
                             body: try manga(id, library: bytes, reply: translation))
        _ = try await kv.put(key: Library.key(ContentHash.data(bytes)), contentType: "application/json", body: bytes)
        let original = await cache.refresh(config, for: volume, client: kv)
        XCTAssertNotNil(original)
        let different = HttpSyncConfig(baseURL: config.baseURL, token: "different-account")
        _ = try await other.put(key: Episode.mangaKey(id + "_other"), contentType: "application/json", body: bytes)
        let missing = await cache.refresh(different, for: volume, client: other)
        XCTAssertNil(missing)
        let reads = await other.readKeys
        XCTAssertTrue(reads.isEmpty)
    }

    func testUnchangedSyncRecoversOnlyMissingInstalledMangaLessonsForOfflineUse() async throws {
        let root = try root(), kv = MemoryVideoKV(), bytes = try library()
        let id = "existing", key = Episode.mangaKey(id), libraryKey = Library.key(ContentHash.data(bytes))
        let cache = VideoGrammarCache(root: root, current: { _ in true })
        try Data("{}".utf8).write(to: root.appending(path: FileNames.pretranslations))
        _ = try await kv.put(key: libraryKey, contentType: "application/json", body: bytes)
        var changes = HttpSyncMapChanges()
        changes.localTranslationRoots = [id: root, "not_installed": root.appending(path: "absent"), "unlisted": root]
        for book in [id, "not_installed", "remote_only", "oversized"] {
            let k = Episode.mangaKey(book)
            _ = try await kv.put(key: k, contentType: "application/json",
                                 body: try manga(book, library: bytes, reply: translation))
            changes.statisticsMetadata[k] = HttpSyncKvKeyMeta(key: k, lastModified: "",
                                                              size: book == "oversized" ? Episode.limit + 1 : nil)
        }
        changes.localTranslationRoots["oversized"] = root
        await cache.backfillManga(changes, config: config, client: kv)
        let restarted = VideoGrammarCache(root: root, current: { _ in true })
        await restarted.backfillManga(changes, config: config, client: kv)
        let reads = await kv.readKeys
        XCTAssertEqual(reads, [key, libraryKey])
        let offline = await restarted.cached(config, for: .manga(syncID: id))
        let hits = await offline?.matches(translation: translation, source: "猫")
        XCTAssertEqual(hits?.map(\.id), [42])
    }

    func testMangaRejectsUnsafeIDsWrongBookAndInvalidReferences() async throws {
        let kv = MemoryVideoKV(), cache = VideoGrammarCache(root: try root(), current: { _ in true })
        let bytes = try library(), id = "book_1"
        let valid = try manga(id, library: bytes, reply: translation)
        for invalid in ["", ".", "..", "a/other", String(repeating: "a", count: 65)] {
            let response = await cache.refresh(config, for: .manga(syncID: invalid), client: kv)
            XCTAssertNil(response)
            XCTAssertThrowsError(try Episode(manga(invalid, library: bytes, reply: translation), syncID: invalid))
        }
        let reads = await kv.readKeys
        XCTAssertTrue(reads.isEmpty)
        XCTAssertThrowsError(try Episode(valid, syncID: "other"))
        XCTAssertThrowsError(try Episode(valid, japanese: movie("one").japanese, translated: movie("one").translated))
        XCTAssertThrowsError(try Episode(episode(movie("one"), library: bytes), syncID: id))
        XCTAssertThrowsError(try Episode(manga(id, library: bytes, reply: translation, ids: [42, 42]), syncID: id))
        XCTAssertThrowsError(try Episode(valid + Data(repeating: 32, count: Episode.limit), syncID: id))
    }

    @MainActor func testVerifiedDownloadReusesLFTrackForCRLFPackWithoutWeakeningLegacyChecks() async throws {
        let kv = MemoryVideoKV(), root = try root()
        let crlf = Data(String(decoding: source, as: UTF8.self).replacingOccurrences(of: "\n", with: "\r\n").utf8)
        let track = try SubtitleTrack(data: crlf, filename: "test.srt")
        let existing = root.appending(path: "Subtitles/\(track.fingerprint).srt")
        XCTAssertEqual(try Data(contentsOf: existing), source)
        XCTAssertNotEqual(track.fingerprint, ContentHash.data(crlf))
        let translated = Data(PretranslatedSRT.render(source: track, translations: [track.cues[0].id: translation]).utf8)
        let media = Data(repeating: 1, count: 10), file = root.appending(path: "sample.mp4")
        try media.write(to: file)
        let item = BookSyncVideo(id: try ContentHash.movie(at: file), title: "Test", container: "mp4",
                                 bytes: media.count, digest: ContentHash.data(media),
                                 japanese: ContentHash.data(crlf), translated: ContentHash.data(translated))
        for (key, data) in [(item.sourceKey, crlf), (item.translationKey, translated), (item.partKey(0), media)] {
            _ = try await kv.put(key: key, contentType: "application/octet-stream", body: data)
        }
        try await publish(item, library: library(), kv: kv)
        let download = try await BookSyncVideoStore(transport: kv).download(item, to: root.appending(path: "Staging")) { _ in }
        let store = VideoLibraryStore(directory: root)
        try await store.install(download, account: config.account) { true }
        XCTAssertEqual(try Data(contentsOf: existing), source)

        let restarted = VideoLibraryStore(directory: root)
        let pinned = restarted.grammarSubject(movieID: item.id, fingerprint: track.fingerprint)
        let legacy = VideoGrammarCache.Subject.video(movieID: item.id, fingerprint: track.fingerprint)
        let oldPin = VideoGrammarCache.Subject.video(movieID: item.id, fingerprint: track.fingerprint,
                                                      revision: .init(account: config.account, entry: item))
        let cache = VideoGrammarCache(root: root, current: { _ in true })
        for target in [legacy, oldPin] {
            let notes = await cache.refresh(config, for: target, client: kv)
            XCTAssertNil(notes)
        }
        try Data("Changed.".utf8).write(to: existing)
        let changed = await cache.refresh(config, for: pinned, client: kv, force: true)
        XCTAssertNil(changed)
        let reads = await kv.readKeys
        XCTAssertFalse(reads.contains(Episode.key(item.translated)))

        try source.write(to: existing)
        let notes = await cache.refresh(config, for: pinned, client: kv, force: true)
        let hits = await notes?.matches(translation: translation, source: "サンプル")
        XCTAssertEqual(hits?.map(\.id), [42])
    }

    @MainActor func testInstalledAndLegacyRevisionsSurviveCatalogueChangeAndOfflineRestart() async throws {
        let kv = MemoryVideoKV(), root = try root(), first = movie("one"), bytes = try library()
        let second = BookSyncVideo(id: first.id, title: first.title, container: first.container, bytes: first.bytes,
                                   digest: first.digest, japanese: first.japanese, translated: ContentHash.text("revision B"))
        let track = try SubtitleTrack(data: source, filename: "test.srt")
        let local = VideoLibraryStore(directory: root)
        let file = root.appending(path: "copy.mp4"), srt = root.appending(path: "translation.srt")
        try Data(repeating: 1, count: first.bytes).write(to: file)
        try PretranslatedSRT.render(source: track, translations: [track.cues[0].id: translation])
            .write(to: srt, atomically: true, encoding: .utf8)
        let download = DownloadedVideo(entry: first, video: file, source: root.appending(path: "original.srt"),
                                       translation: srt, track: track)
        try await local.install(download, account: config.account) { true }
        // Relaunch without having fetched any links during installation.
        let restarted = VideoLibraryStore(directory: root)
        let pinned = restarted.grammarSubject(movieID: first.id, fingerprint: track.fingerprint)
        XCTAssertEqual(pinned, subject(first))
        let legacy = VideoGrammarCache.Subject.video(movieID: first.id, fingerprint: track.fingerprint)
        let cache = VideoGrammarCache(root: root, current: { _ in true })
        try await publish(first, library: bytes, kv: kv)
        let recovered = await cache.refresh(config, for: legacy, client: kv)
        XCTAssertNotNil(recovered)
        try await publish(second, library: bytes, kv: kv)
        _ = try await kv.put(key: Episode.key(second.translated), contentType: "application/json",
                             body: try episode(second, library: bytes, key: VideoGrammarNotes.lineKey("Changed.")))
        let fresh = VideoGrammarCache(root: root, current: { _ in true })
        for target in [pinned, legacy] {
            let updated = await fresh.refresh(config, for: target, client: kv)
            let hits = await updated?.matches(translation: translation, source: "サンプル")
            XCTAssertEqual(hits?.map(\.id), [42])
        }
        let requests = await kv.readKeys
        XCTAssertFalse(requests.contains(Episode.key(second.translated)))
        let replacement = await fresh.refresh(config, for: subject(second), client: kv)
        let changed = await replacement?.matches(translation: "Changed.", source: "サンプル")
        XCTAssertEqual(changed?.map(\.id), [42])
        let offline = VideoGrammarCache(root: root, current: { _ in true })
        for target in [pinned, legacy] {
            let cached = await offline.cached(config, for: target)
            let hits = await cached?.matches(translation: translation, source: "サンプル")
            XCTAssertEqual(hits?.map(\.id), [42])
        }
    }

    @MainActor func testFormattedLessonPreservesRichTextAndLiftsOnlyExampleReadings() throws {
        let sample = """
        ## Purpose

        ### 1

        Use **this expression** after a verb.

        駅（えき）まで 歩（ある）く。  \nI walk to the station.
        (Literally, I walk as far as the station.)

        | Verb | Reading |
        | --- | --- |
        | 行（い）く | いく |

        [More](https://example.invalid) and \u{60}引用（いんよう）\u{60}
        """
        let lesson = GrammarLessonBlock.content(sample)
        XCTAssertEqual(lesson.count, 3)
        guard lesson.count == 3, case let .text(before) = lesson[0],
              case let .example(tokens, translation) = lesson[1],
              case let .text(after) = lesson[2] else { return XCTFail("Missing lesson sections") }
        XCTAssertTrue(String(before.characters).contains("Part 1"))
        XCTAssertTrue(before.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertEqual(tokens.map(\.surface).joined(), "駅まで 歩く。")
        XCTAssertEqual(tokens.compactMap(\.reading), ["えき", "ある"])
        XCTAssertEqual(translation, "I walk to the station.\n(Literally, I walk as far as the station.)")
        XCTAssertTrue(String(after.characters).contains("行（い）く"))
        XCTAssertTrue(String(after.characters).contains("引用（いんよう）"))
        XCTAssertTrue(after.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
    }

    @MainActor func testProseAndUnannotatedExamplesKeepTheirOriginalContent() {
        let input = """
        ## Intro

        Read 町（まち） here.

        （ねこ）です。

        **学校（がっこう）です。**

        - 町（まち）です。
        """
        let parts = GrammarLessonBlock.content(input)
        XCTAssertEqual(parts.count, 1)
        guard case let .text(content) = parts.first else { return XCTFail("Unexpected example") }
        XCTAssertTrue(String(content.characters).contains("Read 町（まち） here."))
        XCTAssertTrue(String(content.characters).contains("（ねこ）です。"))
        XCTAssertTrue(String(content.characters).contains("学校（がっこう）です。"))
    }

    @MainActor func testLessonUsesNativeReadingsInBothColorSchemes() async throws {
        let lesson = VideoGrammarNotes.Match(id: 7, title: "「ので」 Giving a reason", source: "雨なので、バスに乗ります。",
            note: "The speaker explains their choice of transport.", markdown: """
            ## Because

            Use **ので** to explain the circumstances behind a decision.

            ### 1

            雨（あめ）なので、バスに 乗（の）ります。  \nI'm taking the bus because it's raining.

            仕事（しごと）があるので、帰（かえ）ります。  \nI have work, so I'll head home.
            """)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        func examples(_ view: UIView) -> [UITextView] {
            if let text = view as? UITextView, text.text.contains("バスに 乗") { return [text] }
            return view.subviews.flatMap { examples($0) }
        }
        for mode in [UIUserInterfaceStyle.dark, .light] {
            let controller = UIHostingController(rootView: VideoGrammarLesson(match: lesson))
            controller.overrideUserInterfaceStyle = mode
            window.rootViewController = controller
            window.isHidden = false
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(40))
                if let example = examples(controller.view).first, example.bounds.height > 10 { break }
            }
            let example = try XCTUnwrap(examples(controller.view).first)
            XCTAssertEqual(example.text, "雨なので、バスに 乗ります。")
            XCTAssertNotNil(example.attributedText.attribute(NSAttributedString.Key(kCTRubyAnnotationAttributeName as String),
                                                             at: 0, effectiveRange: nil))
            let color = try XCTUnwrap(example.attributedText.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
            XCTAssertEqual(color, mode == .light ? .black : .white)
            XCTAssertGreaterThan(example.bounds.height, 25)
            XCTAssertLessThanOrEqual(example.bounds.width, controller.view.bounds.width)
            let screenshot = UIGraphicsImageRenderer(bounds: controller.view.bounds).image { _ in
                controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: screenshot)
            attachment.name = mode == .dark ? "grammar-dark" : "grammar-light"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor func testSevenColumnLessonScrollsHorizontallyAtCompactAccessibilitySize() async throws {
        let markdown = """
        | Monday | Tuesday | Wednesday | Thursday | Friday | Saturday | Sunday |
        |---|---|---|---|---|---|---|
        | Example | Example | Example | Example | Example | Example | Last column |
        """
        let match = VideoGrammarNotes.Match(id: 42, title: "Sample", source: "サンプル", note: "Example", markdown: markdown)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.isHidden = false
        defer { window.isHidden = true }
        let lesson = UIHostingController(rootView: VideoGrammarLesson(match: match).dynamicTypeSize(.accessibility1))
        parent.addChild(lesson)
        parent.view.addSubview(lesson.view)
        lesson.didMove(toParent: parent)
        lesson.view.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
        func horizontal(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.bounds.width > 0,
               scroll.contentSize.width > scroll.bounds.width + 10, scroll.isScrollEnabled { return scroll }
            return view.subviews.lazy.compactMap { horizontal($0) }.first
        }
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(40))
            if horizontal(lesson.view) != nil { break }
        }
        let scroll = try XCTUnwrap(horizontal(lesson.view))
        XCTAssertLessThanOrEqual(scroll.bounds.width, 320)
        scroll.setContentOffset(CGPoint(x: scroll.contentSize.width - scroll.bounds.width, y: 0), animated: false)
        XCTAssertGreaterThan(scroll.contentOffset.x, 0)
    }

    @MainActor func testOfflineLinksLayOutAndLongLessonScrollsAtAccessibilitySize() async throws {
        let kv = MemoryVideoKV(), root = try root(), item = movie("one")
        let config = self.config
        let cache = VideoGrammarCache(root: root, current: { _ in true })
        let longArticle = String(repeating: "## Sample heading\n\nA **sample** paragraph.\n\n", count: 16)
        try await publish(item, library: library(longArticle), kv: kv)
        let downloaded = await cache.refresh(config, for: subject(item), client: kv)
        let matches = await downloaded?.matches(translation: translation, source: "サンプル")
        let match = try XCTUnwrap(matches?.first)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.isHidden = false
        defer { window.isHidden = true }
        let links = VideoGrammarLinks(cache: cache, subject: subject(item),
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
