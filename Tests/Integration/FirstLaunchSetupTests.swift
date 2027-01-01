import XCTest
import SwiftUI
import UIKit
import WebKit
import CHoshiDicts
import CxxStdlib
@testable import Sui_Manga

nonisolated final class FirstLaunchSetupTests: XCTestCase {
    /// Google Drive sync is gone; its OAuth tokens and saved choices must not outlive it.
    @MainActor func testRetiredDriveSyncLeftoversAreRemovedOnceTheKeychainAllowsIt() throws {
        let suite = "retired-drive-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("client", forKey: "googleClientId")
        defaults.set(true, forKey: "enableAutoSync")
        defaults.set("background", forKey: "httpSync.syncMode")
        var asked: [String] = []
        RetiredDriveSync.removeLeftovers(defaults: defaults) { asked.append($0); return $0 != "refreshToken" }
        XCTAssertEqual(asked, ["accessToken", "refreshToken", "clientId"])
        XCTAssertNil(defaults.object(forKey: "googleClientId"))
        XCTAssertNil(defaults.object(forKey: "enableAutoSync"))
        asked = []
        RetiredDriveSync.removeLeftovers(defaults: defaults) { asked.append($0); return true }
        XCTAssertEqual(asked, ["accessToken", "refreshToken", "clientId"], "A locked Keychain is tried again on the next launch.")
        asked = []
        RetiredDriveSync.removeLeftovers(defaults: defaults) { asked.append($0); return true }
        XCTAssertEqual(asked, [], "Once removed, the Keychain is left alone.")
        XCTAssertEqual(defaults.string(forKey: "httpSync.syncMode"), "background", "The library account's own settings are untouched.")
    }

    /// After "Continue without downloading" the sample's few words must not pass for a dictionary:
    /// a tap then said only that the word was not found.
    @MainActor func testTheSampleGlossaryIsNoDictionaryToLookWordsUpIn() {
        func dictionary(_ title: String, enabled: Bool = true) -> DictionaryInfo {
            var info = DictionaryInfo(index: DictionaryIndex(title: title, format: 3, revision: "1", isUpdatable: false, indexUrl: "", downloadUrl: ""),
                                      path: URL(fileURLWithPath: "/\(title)"))
            info.isEnabled = enabled
            return info
        }
        let sample = dictionary(TutorialManga.glossaryTitle)
        XCTAssertFalse(DictionaryManager.canLookUpWords([]))
        XCTAssertFalse(DictionaryManager.canLookUpWords([sample]))
        XCTAssertFalse(DictionaryManager.canLookUpWords([sample, dictionary("The Bookmark Cat Glossary")]))
        XCTAssertFalse(DictionaryManager.canLookUpWords([sample, dictionary("JMdict", enabled: false)]))
        XCTAssertTrue(DictionaryManager.canLookUpWords([sample, dictionary("JMdict")]))
    }

    /// The licences ask for their text to come with the app.
    @MainActor func testTheAppCarriesItsLicences() throws {
        for (file, words) in [("GPL-3.0", "GNU GENERAL PUBLIC LICENSE\n                       Version 3"),
                              ("LGPL-2.1", "GNU LESSER GENERAL PUBLIC LICENSE\n                       Version 2.1")] {
            let text = try String(contentsOf: XCTUnwrap(Bundle.main.url(forResource: file, withExtension: "txt"), file), encoding: .utf8)
            XCTAssertTrue(text.contains(words), file)
            XCTAssertTrue(text.contains("END OF TERMS AND CONDITIONS"), file)
        }
    }

    @MainActor func testWelcomeCanBeSkippedAndReopened() throws {
        try withSetup { defaults, _ in
            let setup = FirstLaunchSetup(defaults: defaults)
            XCTAssertTrue(setup.isPresented)
            setup.finish()
            let nextLaunch = FirstLaunchSetup(defaults: defaults)
            XCTAssertFalse(nextLaunch.isPresented)
            nextLaunch.showTutorial()
            XCTAssertTrue(nextLaunch.isPresented)
        }
    }

    @MainActor func testLegacyReaderCanReplayWithoutInterruptingFirstLaunch() throws {
        try withSetup { defaults, _ in
            defaults.set(true, forKey: "firstLaunchSetup.hasLaunched")
            let setup = FirstLaunchSetup(defaults: defaults)
            XCTAssertFalse(setup.isPresented)
            setup.showTutorial()
            XCTAssertTrue(setup.isPresented)
        }
    }

    @MainActor func testWelcomeIsLocalAndDoesNotReplaceAnOrdinaryImportOrReturnAfterDeletion() async throws {
        let defaults = UserDefaults.standard
        let key = "seiun.welcomeManga.installation"
        let prior = defaults.object(forKey: key)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.set(prior, forKey: key)
            try? FileManager.default.removeItem(at: temp)
        }
        let manga = try XCTUnwrap(NSDataAsset(name: "SeiunWelcome")?.data)
        let glossary = try XCTUnwrap(NSDataAsset(name: "SeiunWelcomeGlossary")?.data)
        let books = temp.appendingPathComponent("Books")
        let dictionaries = temp.appendingPathComponent("Dictionaries/Term")
        func install() async throws -> BookMetadata {
            try await TutorialManga.install(manga: manga, glossary: glossary, books: books,
                                            dictionaries: dictionaries, registerTutorial: true)
        }
        let sample = try await install()
        let root = books.appendingPathComponent(try XCTUnwrap(sample.folder))
        XCTAssertEqual(sample.lastAccess, .distantPast)
        let stored = try XCTUnwrap(BookStorage.loadMetadata(root: root))
        XCTAssertNil(syncId(for: stored), "No book, bookmark, or deletion should be sent to Book Sync.")
        let source = temp.appendingPathComponent("Seiun Welcome.cbz")
        try manga.write(to: source)
        let other = try await MokuroImportWorker.shared.importBundle(from: source, booksDirectory: books)
        XCTAssertEqual(sample.title, other.title)
        XCTAssertTrue(BookCover(book: stored).showsTutorialCover)
        XCTAssertFalse(BookCover(book: other).showsTutorialCover)
        XCTAssertNotEqual(sample.id, other.id)
        XCTAssertEqual(syncId(for: other), deriveSyncId(other.title))
        var legacy = stored
        legacy.isBundledSample = nil
        legacy.syncId = deriveSyncId(legacy.title)
        XCTAssertNil(syncId(for: legacy))
        XCTAssertTrue(BookCover(book: legacy).showsTutorialCover)
        let replay = try await install()
        XCTAssertEqual(replay.id, sample.id)
        try FileManager.default.removeItem(at: root)
        XCTAssertEqual(WelcomeManga.registeredID, sample.id)
        let added = await FirstLaunchSetup().addWelcomeIfNeeded()
        XCTAssertFalse(added)
        let restored = try await install()
        XCTAssertNotEqual(restored.id, sample.id)
        XCTAssertNotEqual(restored.id, other.id)
        XCTAssertTrue(BookCover(book: restored).showsTutorialCover)
        XCTAssertNil(syncId(for: restored))
    }

    @MainActor func testWelcomeArtworkUpgradePreservesTheBookAndSkipsEditedOrDeletedSamples() async throws {
        let defaults = UserDefaults.standard
        let key = "seiun.welcomeManga.installation"
        let prior = defaults.object(forKey: key)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.set(prior, forKey: key)
            try? FileManager.default.removeItem(at: temp)
        }
        let manga = try XCTUnwrap(NSDataAsset(name: "SeiunWelcome")?.data)
        let glossary = try XCTUnwrap(NSDataAsset(name: "SeiunWelcomeGlossary")?.data)
        let books = temp.appendingPathComponent("Books")
        func install(recoverOnly: Bool) async throws -> BookMetadata {
            try await TutorialManga.install(manga: manga, glossary: glossary, books: books,
                                            dictionaries: temp.appendingPathComponent("Term"),
                                            registerTutorial: true, recoverOnly: recoverOnly)
        }
        let sample = try await install(recoverOnly: false)
        let root = books.appendingPathComponent(try XCTUnwrap(sample.folder))
        let bookmark = Bookmark(chapterIndex: 1, progress: 0.5, characterCount: 3, lastModified: nil)
        try BookStorage.save(bookmark, inside: root, as: FileNames.bookmark)
        let pages = (1...3).map { root.appendingPathComponent("images/page-\($0).jpg") }
        let current = try pages.map { try Data(contentsOf: $0) }
        let text = root.appendingPathComponent(FileNames.mokuro)
        func makeLegacyCopy() throws {
            // Model an earlier set of scans and text without shipping two editions.
            for (file, bytes) in zip(pages, current) {
                try (bytes + Data([0])).write(to: file)
            }
            try Data(#"{"revision":1}"#.utf8).write(to: text)
            WelcomeManga.register(id: sample.id, root: root)
            let receipt = try XCTUnwrap(defaults.data(forKey: key))
            var old = try XCTUnwrap(JSONSerialization.jsonObject(with: receipt) as? [String: Any])
            old.removeValue(forKey: "revision")
            defaults.set(try JSONSerialization.data(withJSONObject: old), forKey: key)
            XCTAssertTrue(WelcomeManga.needsUpgrade)
        }
        for recovery in [true, false] {
            try makeLegacyCopy()
            let upgraded = try await install(recoverOnly: recovery)
            XCTAssertEqual(upgraded.id, sample.id)
            XCTAssertEqual(upgraded.folder, sample.folder)
            XCTAssertEqual(BookStorage.loadBookmark(root: root), bookmark)
            XCTAssertEqual(try pages.map { try Data(contentsOf: $0) }, current)
            XCTAssertEqual(try JSONDecoder().decode(RawMokuro.self, from: Data(contentsOf: text)).pages.count, 3)
            XCTAssertTrue(WelcomeManga.matches(id: sample.id, root: root))
            XCTAssertFalse(WelcomeManga.needsUpgrade)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: books.path).count, 1)
        }

        try makeLegacyCopy()
        try Data("edited".utf8).write(to: pages[0])
        do {
            _ = try await install(recoverOnly: true)
            XCTFail("An altered book must not be upgraded.")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoSuchFile)
        }
        XCTAssertEqual(try Data(contentsOf: pages[0]), Data("edited".utf8))
        try FileManager.default.removeItem(at: root)
        let added = await FirstLaunchSetup().addWelcomeIfNeeded()
        XCTAssertFalse(added)
    }

    @MainActor func testRestoredWelcomeReusesVerifiedPagesAndBookmarkWithoutAdoptingFilesCopies() async throws {
        let defaults = UserDefaults.standard
        let key = "seiun.welcomeManga.installation"
        let prior = defaults.object(forKey: key)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.set(prior, forKey: key)
            try? FileManager.default.removeItem(at: temp)
        }
        let manga = try XCTUnwrap(NSDataAsset(name: "SeiunWelcome")?.data)
        let glossary = try XCTUnwrap(NSDataAsset(name: "SeiunWelcomeGlossary")?.data)
        let books = temp.appendingPathComponent("Books")
        func install(recoverOnly: Bool = false) async throws -> BookMetadata {
            try await TutorialManga.install(manga: manga, glossary: glossary, books: books,
                                            dictionaries: temp.appendingPathComponent("Term"),
                                            registerTutorial: true, recoverOnly: recoverOnly)
        }
        let sample = try await install()
        let root = books.appendingPathComponent(try XCTUnwrap(sample.folder))
        let bookmark = Bookmark(chapterIndex: 2, progress: 1, characterCount: 3, lastModified: nil)
        try BookStorage.save(bookmark, inside: root, as: FileNames.bookmark)

        // A process exit between folder publication and registration.
        defaults.removeObject(forKey: key)
        let resumed = try await install()
        XCTAssertEqual(resumed.id, sample.id)
        XCTAssertTrue(WelcomeManga.matches(id: sample.id, root: root))

        // Restoring Books on a different device leaves that device's unrelated receipt.
        WelcomeManga.register(id: UUID(), root: root)
        let restored = try await install(recoverOnly: true)
        XCTAssertEqual(restored.id, sample.id)
        XCTAssertTrue(WelcomeManga.matches(id: sample.id, root: root))
        XCTAssertEqual(BookStorage.loadBookmark(root: root), bookmark)
        let skipped = await FirstLaunchSetup().addWelcomeIfNeeded(restoredIDs: [sample.id])
        XCTAssertFalse(skipped)

        // Neither a changed text layer nor a regular copy with identical scans may be adopted.
        let archive = temp.appendingPathComponent("Seiun Welcome.cbz")
        try manga.write(to: archive)
        let ordinary = try await MokuroImportWorker.shared.importBundle(from: archive, booksDirectory: books)
        let text = root.appendingPathComponent(FileNames.mokuro)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: text)) as? [String: Any])
        json["extra"] = "changed"
        try JSONSerialization.data(withJSONObject: json).write(to: text)
        defaults.removeObject(forKey: key)
        do {
            _ = try await install(recoverOnly: true)
            XCTFail("Only the unmodified, flagged sample may be recovered.")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoSuchFile)
        }
        XCTAssertNil(WelcomeManga.registeredID)
        XCTAssertNotNil(syncId(for: ordinary))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: books.path).count, 2)
    }

    @MainActor func testOlderTutorialReceiptsStayLocalAfterReplayWithoutClaimingUserBooks() throws {
        try withSetup { defaults, root in
            let old = UUID(), cat = UUID()
            func receipt(_ id: UUID) throws -> Data {
                try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "digests": []] as [String: Any])
            }
            defaults.set(try receipt(old), forKey: "seiun.welcomeManga.installation")
            defaults.set(try receipt(cat), forKey: "seiun.bookmarkCat.installation")
            let images = root.appendingPathComponent(FileNames.mokuroImages)
            try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: root.appendingPathComponent(FileNames.mokuro))
            for index in 1...3 {
                try Data([UInt8(index)]).write(to: images.appendingPathComponent("page-\(index).jpg"))
            }
            let current = UUID()
            WelcomeManga.register(id: current, root: root, defaults: defaults)
            XCTAssertTrue(WelcomeManga.matches(id: current, root: root, defaults: defaults))
            XCTAssertFalse(WelcomeManga.matches(id: old, root: root, defaults: defaults))
            XCTAssertTrue(WelcomeManga.isLocalSample(id: old, title: "Seiun Welcome", defaults: defaults))
            XCTAssertTrue(WelcomeManga.isLocalSample(id: cat, title: "The Bookmark Cat", defaults: defaults))
            XCTAssertFalse(WelcomeManga.isLocalSample(id: UUID(), title: "Seiun Welcome", defaults: defaults))
            XCTAssertFalse(WelcomeManga.isLocalSample(id: UUID(), title: "The Bookmark Cat", defaults: defaults))
        }
    }

    @MainActor func testBundledTutorialImportsThreeSelectablePagesAndOfflineGlossary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let books = directory.appendingPathComponent("Books", isDirectory: true)
        let dictionaries = directory.appendingPathComponent("Dictionaries/Term", isDirectory: true)
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        let manga = try XCTUnwrap(NSDataAsset(name: "SeiunWelcome")?.data)
        let glossary = try XCTUnwrap(NSDataAsset(name: "SeiunWelcomeGlossary")?.data)
        let book = try await TutorialManga.install(manga: manga, glossary: glossary, books: books, dictionaries: dictionaries)
        let folder = try XCTUnwrap(book.folder)
        let bookRoot = books.appendingPathComponent(folder)
        let raw = try JSONDecoder().decode(RawMokuro.self, from: Data(contentsOf: bookRoot.appendingPathComponent(FileNames.mokuro)))
        XCTAssertEqual(raw.pages.count, 3)
        for page in raw.pages {
            XCTAssertFalse(page.blocks.isEmpty)
            XCTAssertFalse(page.blocks.flatMap(\.lines).joined().isEmpty)
            XCTAssertNotNil(UIImage(contentsOfFile: bookRoot.appendingPathComponent(page.imgPath).path))
        }
        let glossaryFolder = dictionaries.appendingPathComponent(TutorialManga.glossaryTitle)
        XCTAssertTrue(DictionaryDownloads.isImportedDictionary(at: glossaryFolder))
        XCTAssertTrue(backupMatches("Books", staging: books, fileManager: .default))
        XCTAssertTrue(backupMatches("Dictionaries", staging: dictionaries.deletingLastPathComponent(), fileManager: .default))
        var query = DictionaryQuery()
        query.add_term_dict(std.string(glossaryFolder.path(percentEncoded: false)))
        XCTAssertEqual(raw.pages.map(\.blocks.count), [3, 4, 1])
        XCTAssertTrue(raw.pages.allSatisfy { $0.blocks.allSatisfy { $0.vertical } })
        let settings = raw.pages[1].blocks[1]
        let video = raw.pages[1].blocks[2]
        XCTAssertTrue(settings.lines.joined().contains("ふりがな"))
        XCTAssertTrue(video.lines.joined().contains("動画"))
        XCTAssertLessThan(try XCTUnwrap(settings.box.dropFirst(2).first), try XCTUnwrap(video.box.first))
        XCTAssertEqual(raw.pages[0].blocks[2].lines.first, "単語をタップ！")
        XCTAssertEqual(raw.pages[1].blocks[3].lines.joined(separator: "\n"), WelcomeManga.lesson.bubbleText)
        for word in ["単語", "星雲", "設定", "字幕", "意味", "読める", "楽しんで"] {
            XCTAssertFalse(Array(query.query(std.string(word))).isEmpty, word)
        }
        let replay = try await TutorialManga.install(manga: manga, glossary: glossary, books: books, dictionaries: dictionaries)
        XCTAssertEqual(replay.folder, book.folder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: books.path), [folder])
    }

    @MainActor private func withSetup(_ test: @MainActor (UserDefaults, URL) throws -> Void) throws {
        let suite = "FirstLaunchSetupTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        try test(defaults, directory)
    }
}

nonisolated final class DictionaryDownloadTests: XCTestCase {
    func testFirstLaunchRequiresValidStarterDictionariesAndKeepsAppleIndex() throws {
        let live = try HoshiCore.call("dictionary.catalog", payload: [:])
        let starters = try DictionaryManager.starterDictionaries(from: live)
        XCTAssertTrue(starters.contains { $0.type == .term && $0.url.hasSuffix("/JMdict_english.json") })
        XCTAssertTrue(starters.contains { $0.type == .frequency && $0.name == "Jiten" })
        let term: [String: Any] = ["starter": true, "type": "Term", "name": "Term", "indexUrl": "https://example.org/term"]
        let frequency: [String: Any] = ["starter": true, "type": "Frequency", "name": "Frequency", "indexUrl": "https://example.org/freq"]
        XCTAssertEqual(try DictionaryManager.starterDictionaries(from: [term, frequency]).count, 2)
        XCTAssertThrowsError(try DictionaryManager.starterDictionaries(from: NSNull()))
        XCTAssertThrowsError(try DictionaryManager.starterDictionaries(from: []))
        XCTAssertThrowsError(try DictionaryManager.starterDictionaries(from: [term]))
        for key in ["name", "type", "indexUrl"] {
            var broken = frequency
            broken[key] = 42
            XCTAssertThrowsError(try DictionaryManager.starterDictionaries(from: [term, broken]))
        }
    }

    func testGitHubArchiveTimeoutFallsBackToOfficialAssetAPIAndCleansErrorFiles() async throws {
        let stub = DictionaryDownloadStub([
            .init(status: 504, body: Data("Gateway timeout".utf8)),
            .init(status: 504, body: Data("Gateway timeout".utf8)),
            .init(status: 200, body: Data(#"{"assets":[{"name":"dictionary.zip","url":"https://api.github.com/repos/example/dictionary/releases/assets/42"}]}"#.utf8)),
            .init(status: 200, body: Self.fixtureArchive)
        ])
        let source = URL(string: "https://github.com/example/dictionary/releases/latest/download/dictionary.zip")!
        let file = try await DictionaryDownloads.archive(from: source, resolveFallback: { url in
            try await DictionaryDownloads.githubReleaseAsset(for: url, load: { try await stub.data($0) })
        }, load: { try await stub.download($0) })
        defer { try? FileManager.default.removeItem(at: file) }
        let requests = await stub.requests, files = await stub.files
        XCTAssertEqual(requests.count, 4, "One browser retry, one metadata request, one API asset request")
        XCTAssertEqual(requests[2].url?.absoluteString, "https://api.github.com/repos/example/dictionary/releases/latest")
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertEqual(requests[3].url?.absoluteString, "https://api.github.com/repos/example/dictionary/releases/assets/42")
        XCTAssertEqual(requests[3].value(forHTTPHeaderField: "Accept"), "application/octet-stream")
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[1].path))
        XCTAssertEqual(try Data(contentsOf: file), Self.fixtureArchive)
    }

    func testGitHubIndexFallbackUsesTaggedReleaseAndDecodesDictionaryMetadata() async throws {
        let index = Data(#"{"title":"Starter","format":3,"revision":"1","isUpdatable":false,"indexUrl":"","downloadUrl":""}"#.utf8)
        let stub = DictionaryDownloadStub([
            .init(status: 404, body: Data()),
            .init(status: 200, body: Data(#"{"assets":[{"name":"dictionary.json","url":"https://api.github.com/repos/example/dictionary/releases/assets/43"}]}"#.utf8)),
            .init(status: 200, body: index)
        ])
        let source = URL(string: "https://github.com/example/dictionary/releases/download/v1/dictionary.json")!
        let data = try await DictionaryDownloads.fetch(from: source, resolveFallback: { url in
            try await DictionaryDownloads.githubReleaseAsset(for: url, load: { try await stub.data($0) })
        }, load: { try await stub.data($0) })
        XCTAssertEqual(try JSONDecoder().decode(DictionaryIndex.self, from: data).title, "Starter")
        let requests = await stub.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[1].url?.path, "/repos/example/dictionary/releases/tags/v1")
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Accept"), "application/octet-stream")
    }

    func testGitHubFallbackDoesNotRewriteUnrecognizedOrUnrelatedURLs() async throws {
        let stub = DictionaryDownloadStub([])
        for source in ["https://example.test/owner/repo/releases/latest/download/index.json",
                       "https://github.com/owner/repo/blob/main/index.json",
                       "https://github.com/owner/repo/issues/1",
                       "http://github.com/owner/repo/releases/latest/download/index.json"] {
            let result = try await DictionaryDownloads.githubReleaseAsset(for: URL(string: source)!, load: { try await stub.data($0) })
            XCTAssertNil(result)
        }
        let requests = await stub.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testExpiredReleaseRedirectRetriesWithoutCacheAndCleansUpErrorPage() async throws {
        let stub = DictionaryDownloadStub([
            .init(status: 618, body: Data("jwt:expired".utf8)),
            .init(status: 200, body: Self.fixtureArchive)
        ])
        let source = URL(string: "https://github.com/example/dictionary/releases/latest/download/dict.zip")!
        let file = try await DictionaryDownloads.archive(from: source, load: { try await stub.download($0) })
        defer { try? FileManager.default.removeItem(at: file) }
        let requests = await stub.requests, files = await stub.files
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertEqual(requests[1].cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertNotNil(URLComponents(url: try XCTUnwrap(requests[1].url), resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "sui_retry" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertEqual(try Data(contentsOf: file), Self.fixtureArchive)
    }

    func testHTTPErrorDoesNotReachImporterOrLeaveATemporaryFile() async throws {
        let stub = DictionaryDownloadStub([.init(status: 404, body: Data("Not found".utf8))])
        do {
            _ = try await DictionaryDownloads.archive(from: Self.source, load: { try await stub.download($0) })
            XCTFail("An HTTP error page must never reach the native importer")
        } catch DictionaryDownloadError.httpStatus(let status) { XCTAssertEqual(status, 404) }
        let requests = await stub.requests, files = await stub.files
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(files.first).path))
    }

    func testHTMLSuccessResponseDoesNotReachImporterOrLeaveATemporaryFile() async throws {
        let stub = DictionaryDownloadStub([.init(status: 200, body: Data("<!doctype html>Unavailable".utf8))])
        do {
            _ = try await DictionaryDownloads.archive(from: Self.source, load: { try await stub.download($0) })
            XCTFail("An HTML page must never reach the native importer")
        } catch DictionaryDownloadError.invalidArchive { }
        let files = await stub.files
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(files.first).path))
    }

    func testDownloadedTemporaryFileImportsWithNativeBackendAndSupportsLookup() async throws {
        let stub = DictionaryDownloadStub([.init(status: 200, body: Self.fixtureArchive)])
        let file = try await DictionaryDownloads.archive(from: Self.source, load: { try await stub.download($0) })
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: destination)
        }
        XCTAssertEqual(file.pathExtension, "tmp", "URLSession temporary files have no .zip extension")
        let title = try DictionaryDownloads.importArchive(at: file, to: destination)
        XCTAssertEqual(title, "Starter fixture")
        let installed = destination.appendingPathComponent(title)
        XCTAssertTrue(DictionaryDownloads.isImportedDictionary(at: installed))
        let index = try JSONDecoder().decode(DictionaryIndex.self, from: Data(contentsOf: installed.appendingPathComponent("index.json")))
        XCTAssertEqual(index.title, title)
        var query = DictionaryQuery()
        query.add_term_dict(std.string(installed.path(percentEncoded: false)))
        XCTAssertFalse(Array(query.query(std.string("猫"))).isEmpty)
    }

    func testInterruptedImportIsNotMistakenForAnInstalledDictionary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("{\"title\":\"Interrupted\",\"format\":3,\"revision\":\"1\"}".utf8).write(to: root.appendingPathComponent("index.json"))
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("blobs.bin"))
        XCTAssertFalse(DictionaryDownloads.isImportedDictionary(at: root), "Index metadata is written before import finishes")
        try Data().write(to: root.appendingPathComponent(".hoshidicts_1"))
        XCTAssertFalse(DictionaryDownloads.isImportedDictionary(at: root), "Missing native indexes are not usable")
    }

    /// iOS can launch the app before the first unlock after a restart, when it can list its files
    /// but not read them. Every dictionary was then deleted as an unfinished import.
    @MainActor func testADictionaryThatCannotBeReadYetIsKeptAndComesBack() throws {
        let fm = FileManager.default, manager = DictionaryManager.shared
        let root = try BookStorage.getAppDirectory().appendingPathComponent("Dictionaries"), config = root.appendingPathComponent("config.json")
        let term = root.appendingPathComponent("Term"), previous = try? Data(contentsOf: config)
        let archive = fm.temporaryDirectory.appendingPathComponent("locked-\(UUID().uuidString).tmp")
        try Self.fixtureArchive.write(to: archive)
        let staging = fm.temporaryDirectory.appendingPathComponent("locked-\(UUID().uuidString)")
        let title = try DictionaryDownloads.importArchive(at: archive, to: staging)
        let name = "Locked-\(UUID().uuidString)", installed = term.appendingPathComponent(name), index = installed.appendingPathComponent("index.json")
        try fm.createDirectory(at: term, withIntermediateDirectories: true)
        try fm.moveItem(at: staging.appendingPathComponent(title), to: installed)
        let unfinished = term.appendingPathComponent("Unfinished-\(UUID().uuidString)")
        try fm.createDirectory(at: unfinished, withIntermediateDirectories: true)
        try fm.copyItem(at: index, to: unfinished.appendingPathComponent("index.json"))
        // Every file is there and can be read, but the index makes no sense.
        let corrupt = term.appendingPathComponent("Corrupt-\(UUID().uuidString)")
        try fm.copyItem(at: installed, to: corrupt)
        try Data("not json".utf8).write(to: corrupt.appendingPathComponent("index.json"))
        defer {
            for url in [archive, staging, installed, unfinished, corrupt] { try? fm.removeItem(at: url) }
            if let previous { try? previous.write(to: config, options: .atomic) } else { try? fm.removeItem(at: config) }
            manager.loadDictionaries()
            manager.rebuildLookupQuery()
        }
        func shown() -> DictionaryInfo? { manager.termDictionaries.first { $0.path.lastPathComponent == name } }
        manager.loadDictionaries()
        XCTAssertFalse(fm.fileExists(atPath: unfinished.path), "an import that never finished is still removed")
        XCTAssertFalse(fm.fileExists(atPath: corrupt.path), "one that can never be shown is not left taking up space")
        manager.toggleDictionary(id: try XCTUnwrap(shown()).id, enabled: false, type: .term)

        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: index.path)
        manager.loadDictionaries()
        XCTAssertNil(shown())
        XCTAssertTrue(fm.fileExists(atPath: index.path))
        manager.moveDictionary(from: IndexSet(), to: 0, type: .term) // Saves the list without it.
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: index.path)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(try XCTUnwrap(shown()).isEnabled, false, "its place and choice were kept too")
    }

    @MainActor func testDictionaryClearAppearsDuringKanaCompositionWithoutCommittingIt() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let before = scene.windows.first(where: \.isKeyWindow), window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; before?.makeKeyAndVisible() }
        var query = ""
        let bar = DictionarySearchBar(text: Binding(get: { query }, set: { query = $0 }), isFocused: .constant(true)) {
            XCTFail("Editing marked text should never submit a search")
        }
        window.rootViewController = UIHostingController(rootView: bar)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        @MainActor func searchField(_ view: UIView) -> SearchField? {
            if let field = view as? SearchField { return field }
            for child in view.subviews { if let field = searchField(child) { return field } }
            return nil
        }
        let field = try XCTUnwrap(searchField(window))
        XCTAssertTrue(field.isFirstResponder || field.becomeFirstResponder())
        let blankWidth = field.bounds.width
        XCTAssertGreaterThan(blankWidth, 80)
        field.setMarkedText("ねこ", selectedRange: NSRange(location: 2, length: 0))
        field.sendActions(for: .editingChanged)
        // Only the trailing Clear button takes space away from this field.
        for _ in 0..<40 where field.bounds.width >= blankWidth - 8 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertLessThan(field.bounds.width, blankWidth - 8)
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertNotNil(field.markedTextRange)
        XCTAssertEqual(field.text, "ねこ")
        XCTAssertEqual(query, "")
        field.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
        field.unmarkText()
        field.sendActions(for: .editingChanged)
        for _ in 0..<40 where field.bounds.width < blankWidth - 1 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(field.bounds.width, blankWidth, accuracy: 1)
        XCTAssertEqual(query, "")
    }

    @MainActor private func withSearchPage(
        settings: UserConfig, check: @MainActor (UIWindow, @MainActor () throws -> Void) async throws -> Void
    ) async throws {
        let fm = FileManager.default, manager = DictionaryManager.shared
        let root = try BookStorage.getAppDirectory().appendingPathComponent("Dictionaries"), config = root.appendingPathComponent("config.json")
        let previous = try? Data(contentsOf: config)
        let archive = fm.temporaryDirectory.appendingPathComponent("search-\(UUID().uuidString).tmp"), staging = archive.appendingPathExtension("d")
        try Self.fixtureArchive.write(to: archive)
        let title = try DictionaryDownloads.importArchive(at: archive, to: staging)
        let installed = root.appendingPathComponent("Term/Search-\(UUID().uuidString)")
        defer {
            for url in [archive, staging, installed] { try? fm.removeItem(at: url) }
            if let previous { try? previous.write(to: config, options: .atomic) } else { try? fm.removeItem(at: config) }
            manager.loadDictionaries()
            manager.rebuildLookupQuery()
        }
        // Whatever this simulator has installed must not answer.
        for dictionary in manager.termDictionaries { manager.toggleDictionary(id: dictionary.id, enabled: false, type: .term) }
        XCTAssertFalse(manager.canLookUpWords)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let before = scene.windows.first(where: \.isKeyWindow), window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { DictionarySearchView(initialQuery: "猫", initialAutofocus: false) }.environment(settings))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; before?.makeKeyAndVisible() }
        try await check(window) {
            try fm.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: staging.appendingPathComponent(title), to: installed)
            // As the import does once the files are in place.
            manager.loadDictionaries()
            manager.rebuildLookupQuery()
            XCTAssertTrue(manager.canLookUpWords)
        }
    }

    /// A reader who searches first and gets a dictionary then was still told that nothing was found.
    @MainActor func testASearchThatFoundNothingIsRepeatedOnceADictionaryIsThere() async throws {
        try await withSearchPage(settings: UserConfig()) { window, install in
            @MainActor func pages(in view: UIView) -> [WKWebView] { (view as? WKWebView).map { [$0] } ?? view.subviews.flatMap(pages(in:)) }
            @MainActor func shows(_ word: String) async -> Bool {
                for page in pages(in: window) where (try? await page.evaluateJavaScript("document.body.innerText.includes('\(word)')")) as? Bool == true { return true }
                return false
            }
            try await Task.sleep(for: .seconds(1))
            let early = await shows("cat")
            XCTAssertFalse(early)

            try install()
            var found = false
            for _ in 0..<100 where !found {
                try await Task.sleep(for: .milliseconds(100))
                found = await shows("cat")
            }
            XCTAssertTrue(found, "the search was not repeated")
        }
    }

    @MainActor func testDictionaryChangesRefreshTheSubmittedWordAndKeepUnsentText() async throws {
        let settings = UserConfig(), manager = DictionaryManager.shared
        let autoplay = settings.audioEnableAutoplay
        defer { settings.audioEnableAutoplay = autoplay }
        settings.audioEnableAutoplay = false
        try await withSearchPage(settings: settings) { window, install in
            @MainActor func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
                if let match = view as? T { return match }
                return view.subviews.lazy.compactMap { find(type, in: $0) }.first
            }
            @MainActor func expect(_ condition: String, line: UInt = #line) async throws {
                for _ in 0..<100 {
                    if let page = find(WKWebView.self, in: window),
                       (try? await page.evaluateJavaScript("document.readyState === 'complete' && (\(condition))")) as? Bool == true {
                        return
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTFail("Visible definition did not reflect dictionary change: \(condition)", line: line)
            }

            try install()
            try await expect("document.body.innerText.includes('cat')")
            let field = try XCTUnwrap(find(SearchField.self, in: window))
            XCTAssertEqual(field.text, "猫")
            field.text = "犬"
            field.sendActions(for: .editingChanged)
            let dict = try XCTUnwrap(manager.termDictionaries.first(where: \.isEnabled))
            manager.toggleDictionary(id: dict.id, enabled: false, type: .term)
            XCTAssertFalse(manager.canLookUpWords)
            try await expect("!document.body.innerText.includes('cat') && !document.querySelector('.mine-button')")
            manager.toggleDictionary(id: dict.id, enabled: true, type: .term)
            try await expect("document.body.innerText.includes('cat')")
            // Only an explicit submission should start autoplay.
            try await expect("window.refreshingResult")
            XCTAssertEqual(find(SearchField.self, in: window)?.text, "犬")
        }
    }

    @MainActor func testDictionaryDefersNewAndEmptySearchesAndSourceChangesUntilAnkiHasTheCard() async throws {
        let settings = UserConfig(), autoplay = settings.audioEnableAutoplay
        defer { settings.audioEnableAutoplay = autoplay }
        settings.audioEnableAutoplay = false
        try await withSearchPage(settings: settings) { window, install in
            @MainActor func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
                if let match = view as? T { return match }
                return view.subviews.lazy.compactMap { find(type, in: $0) }.first
            }
            @MainActor func expectCat(_ present: Bool, line: UInt = #line) async throws {
                for _ in 0..<100 {
                    if let web = find(WKWebView.self, in: window),
                       (try? await web.evaluateJavaScript("document.readyState === 'complete' && !window.pendingDraft && document.body.innerText.includes('cat') === \(present)")) as? Bool == true { return }
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTFail("Dictionary did not publish the deferred result", line: line)
            }
            @MainActor func submit(_ text: String) throws {
                let field = try XCTUnwrap(find(SearchField.self, in: window))
                field.text = text
                field.sendActions(for: .editingChanged)
                let delegate = try XCTUnwrap(field.delegate)
                XCTAssertEqual(delegate.textFieldShouldReturn?(field), true)
                delegate.textFieldDidEndEditing?(field)
            }
            @MainActor func duringDraft(_ action: () throws -> Void, line: UInt = #line) async throws {
                let web = try XCTUnwrap(find(WKWebView.self, in: window))
                _ = try await web.evaluateJavaScript("window.pendingDraft = true")
                let draft = UUID().uuidString
                CardInProgress.shared.begin(draft)
                defer { CardInProgress.shared.end(draft) }
                try action()
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertTrue(find(WKWebView.self, in: window) === web, line: line)
                let keptDraft = try? await web.evaluateJavaScript("window.pendingDraft === true && document.body.innerText.includes('cat')")
                XCTAssertEqual(keptDraft as? Bool, true, line: line)
            }

            try install()
            try await expectCat(true)
            try await duringDraft { DictionaryManager.shared.rebuildLookupQuery() }
            try await expectCat(true)
            try await duringDraft { try submit("犬") }
            try await expectCat(false)
            try submit("猫")
            try await expectCat(true)
            try await duringDraft { try submit("   ") }
            try await expectCat(false)
        }
    }

    @MainActor func testDictionaryRefreshesVisibleGlossaryAndStyleAfterChangingDisplayPreferences() async throws {
        let settings = UserConfig(), manager = DictionaryManager.shared
        let mode = settings.collapseMode, expand = settings.expandFirstDictionary
        let compact = settings.compactGlossaries, css = settings.customCSS, autoplay = settings.audioEnableAutoplay
        defer {
            settings.collapseMode = mode
            settings.expandFirstDictionary = expand
            settings.compactGlossaries = compact
            settings.customCSS = css
            settings.audioEnableAutoplay = autoplay
        }
        settings.collapseMode = .expandAll
        settings.expandFirstDictionary = false
        settings.compactGlossaries = false
        settings.customCSS = ""
        settings.audioEnableAutoplay = false

        try await withSearchPage(settings: settings) { window, install in
            @MainActor func page(_ view: UIView) -> WKWebView? {
                if let web = view as? WKWebView { return web }
                return view.subviews.lazy.compactMap { page($0) }.first
            }
            @MainActor func expect(_ condition: String, line: UInt = #line) async throws {
                for _ in 0..<100 {
                    if let web = page(window),
                       (try? await web.evaluateJavaScript("Boolean(\(condition))")) as? Bool == true { return }
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTFail("Visible glossary did not reflect display settings: \(condition)", line: line)
            }
            try install()
            try await expect("document.querySelector('.glossary-group')?.open && document.body.innerText.includes('cat')")
            settings.collapseMode = .collapseAll
            settings.compactGlossaries = true
            settings.customCSS = ".entry { --example: enabled; }"
            try await expect("""
                document.querySelector('.glossary-group')?.open === false &&
                document.getElementById('popup-compact-glossaries') &&
                getComputedStyle(document.querySelector('.entry')).getPropertyValue('--example').trim() === 'enabled' &&
                window.refreshingResult
                """)
            let title = try XCTUnwrap(manager.termDictionaries.first(where: \.isEnabled)?.index.title)
            let wasCollapsed = manager.collapsedDictionaries.contains(title)
            if wasCollapsed { manager.toggleCollapsedDictionary(title: title) }
            defer {
                if manager.collapsedDictionaries.contains(title) != wasCollapsed {
                    manager.toggleCollapsedDictionary(title: title)
                }
            }
            settings.collapseMode = .custom
            settings.compactGlossaries = false
            settings.customCSS = ""
            try await expect("window.collapseMode === 'Custom' && document.querySelector('.glossary-group')?.open && !document.getElementById('popup-custom-css') && !document.getElementById('popup-compact-glossaries')")
            manager.toggleCollapsedDictionary(title: title)
            try await expect("document.querySelector('.glossary-group')?.open === false && window.refreshingResult")
            settings.expandFirstDictionary = true
            try await expect("document.querySelector('.glossary-group')?.open && window.refreshingResult")
            // Keep the page supplying an Anki draft intact until the card has its content.
            let prior = try XCTUnwrap(page(window)), draft = UUID().uuidString
            CardInProgress.shared.begin(draft)
            defer { CardInProgress.shared.end(draft) }
            settings.expandFirstDictionary = false
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(page(window) === prior)
            CardInProgress.shared.end(draft)
            try await expect("document.querySelector('.glossary-group')?.open === false && window.refreshingResult")
        }
    }

    @MainActor func testDictionaryRefreshesAnkiAndAudioForTheVisibleResult() async throws {
        let anki = AnkiManager.shared, settings = UserConfig()
        let mode = anki.useAnkiConnect, reachable = anki.isAnkiConnectReachable
        let deck = anki.selectedDeck, type = anki.selectedNoteType, models = anki.availableNoteTypes
        let mappings = anki.fieldMappings, words = anki.savedWords, dupes = anki.allowDupes
        let sources = settings.audioSources, autoplay = settings.audioEnableAutoplay
        defer {
            anki.useAnkiConnect = mode
            anki.isAnkiConnectReachable = reachable
            anki.selectedDeck = deck
            anki.selectedNoteType = type
            anki.availableNoteTypes = models
            anki.fieldMappings = mappings
            anki.savedWords = words
            anki.allowDupes = dupes
            settings.audioSources = sources
            settings.audioEnableAutoplay = autoplay
        }
        anki.useAnkiConnect = false
        anki.selectedDeck = nil
        anki.selectedNoteType = "Basic"
        anki.availableNoteTypes = [.init(name: "Basic", fields: ["Front", "Back"])]
        anki.fieldMappings = ["Front": "{expression}"]
        anki.savedWords = ["猫"]
        anki.allowDupes = false
        settings.audioSources = []
        settings.audioEnableAutoplay = false

        try await withSearchPage(settings: settings) { window, install in
            try install()
            @MainActor func page(_ view: UIView) -> WKWebView? {
                if let web = view as? WKWebView { return web }
                return view.subviews.lazy.compactMap { page($0) }.first
            }
            @MainActor func expect(_ condition: String, line: UInt = #line) async throws {
                let script = """
                (() => {
                    const mine = document.querySelector('.mine-button'), audio = document.querySelector('.audio-button');
                    return document.body.innerText.includes('cat') && Boolean(\(condition));
                })()
                """
                for _ in 0..<100 {
                    if let web = page(window), (try? await web.evaluateJavaScript(script)) as? Bool == true { return }
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTFail("Existing dictionary result did not reflect settings: \(condition)", line: line)
            }
            try await expect("!mine && audio?.getAttribute('aria-label') === 'Play pronunciation for 猫' && !window.audioSources?.length")
            anki.selectedDeck = "Default"
            try await expect("mine?.disabled && mine.classList.contains('duplicate')")
            let mobilePage = try XCTUnwrap(page(window))
            // Replacing the backup can keep the same word count but change the visible result.
            anki.savedWords = ["犬"]
            try await expect("mine?.disabled === false && !mine.classList.contains('duplicate')")
            anki.savedWords = ["猫"]
            try await expect("mine?.disabled && mine.classList.contains('duplicate')")
            XCTAssertTrue(page(window) === mobilePage, "Importing Anki history should update buttons in place")
            anki.useAnkiConnect = true
            try await expect("window.useAnkiConnect && !mine")
            let originalPage = try XCTUnwrap(page(window))
            _ = try await originalPage.evaluateJavaScript("window.originalEntry = document.querySelector('.entry'); true")
            anki.isAnkiConnectReachable = true
            try await expect("window.useAnkiConnect && mine?.disabled === false && !window.needsAudio")
            XCTAssertTrue(page(window) === originalPage, "Anki discovery must not close a nested dictionary lookup")
            let keptEntry = try? await originalPage.evaluateJavaScript("window.originalEntry === document.querySelector('.entry')")
            XCTAssertEqual(keptEntry as? Bool, true)
            anki.fieldMappings["Back"] = "{audio}"
            try await expect("window.needsAudio && audio && !window.audioSources?.length")
            settings.audioSources = [UserConfig.localAudioSource]
            try await expect("audio && window.audioSources?.length === 1 && mine?.disabled === false")
            anki.selectedDeck = nil
            try await expect("!mine && audio")
        }
    }

    func testNativeUpdatePublishesCompletedDictionaryAndPreservesOldFilesOnFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("dictionary.tmp")
        try Self.fixtureArchive.write(to: archive)
        let directory = root.appendingPathComponent("dictionaries")
        let title = try DictionaryDownloads.importArchive(at: archive, to: directory)
        let installed = directory.appendingPathComponent(title)
        let oldIndex = try Data(contentsOf: installed.appendingPathComponent("index.json"))
        let oldBlobs = try Data(contentsOf: installed.appendingPathComponent("blobs.bin"))
        // Same title, but no banks: native import writes index metadata and then fails.
        try Data(base64Encoded: "UEsDBBQAAAAIAGwHaV2VCZOkWQAAAGgAAAAKAAAAaW5kZXguanNvbi3LQQqAMAxE0atI1q5012tIDxBpCoHaSBq1IN7dCG7/vLnB2ApBgMVQjXTI3O1QghGy6IYGYR5B6eTGUt1NvnCLe0LD9XtmLI281UQ9anHiIslVi2D6w/MCUEsBAhQDFAAAAAgAbAdpXZUJk6RZAAAAaAAAAAoAAAAAAAAAAAAAAIABAAAAAGluZGV4Lmpzb25QSwUGAAAAAAEAAQA4AAAAgQAAAAAA")!.write(to: archive)
        XCTAssertThrowsError(try DictionaryDownloads.importArchive(at: archive, to: directory))
        XCTAssertTrue(DictionaryDownloads.isImportedDictionary(at: installed))
        XCTAssertEqual(try Data(contentsOf: installed.appendingPathComponent("index.json")), oldIndex)
        XCTAssertEqual(try Data(contentsOf: installed.appendingPathComponent("blobs.bin")), oldBlobs)

        // Replacing a complete same-title dictionary must also succeed on the native filesystem.
        try Self.fixtureArchive.write(to: archive)
        XCTAssertEqual(try DictionaryDownloads.importArchive(at: archive, to: directory), title)
        XCTAssertTrue(DictionaryDownloads.isImportedDictionary(at: installed))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [title])
        var query = DictionaryQuery()
        query.add_term_dict(std.string(installed.path(percentEncoded: false)))
        XCTAssertFalse(Array(query.query(std.string("猫"))).isEmpty)
    }

    func testNativeImportFailurePreservesItsDiagnostic() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("invalid.tmp")
        try Data("Invalid archive".utf8).write(to: file)
        XCTAssertThrowsError(try DictionaryDownloads.importArchive(at: file, to: root.appendingPathComponent("output"))) { error in
            XCTAssertTrue(error.localizedDescription.contains("failed to open zip"), error.localizedDescription)
        }
    }

    private static let source = URL(string: "https://example.test/dictionary.zip")!
    // A generated Yomitan fixture containing one term (猫 → cat), not third-party dictionary data.
    private static let fixtureArchive = Data(base64Encoded: "UEsDBBQAAAAIAJ0GaV1P832mWQAAAGgAAAAKAAAAaW5kZXguanNvbi3LQQqAMAxE0atI1m7EXa8hPUCkKQRqI2nUgnh3I7j98+YGYysEARZDNdIhc7dDCUbIohsahHkEpZMbS3U3+cIt7gkN1++ZsTTyVhP1qMWJiyRXLYLpD88LUEsDBBQAAAAIAJ0GaV0ddlWSIwAAACcAAAAQAAAAdGVybV9iYW5rXzEuanNvbouOVnres1pJR+lx49rHjZOBDDAy0IlWSk4sUYrVMQRyY2MBUEsBAhQDFAAAAAgAnQZpXU/zfaZZAAAAaAAAAAoAAAAAAAAAAAAAAIABAAAAAGluZGV4Lmpzb25QSwECFAMUAAAACACdBmldHXZVkiMAAAAnAAAAEAAAAAAAAAAAAAAAgAGBAAAAdGVybV9iYW5rXzEuanNvblBLBQYAAAAAAgACAHYAAADSAAAAAAA=")!
}

/// Explicitly enabled on a disposable simulator; ordinary unit tests never require the internet.
nonisolated final class DefaultDictionaryLiveTests: XCTestCase {
    @MainActor func testPublicManagerRecoversInterruptedDefaultInstallationAndCompletesUsableSetup() async throws {
        guard ProcessInfo.processInfo.environment["HOSHI_TEST_LIVE_DICTIONARIES"] == "1" else {
            throw XCTSkip("Set HOSHI_TEST_LIVE_DICTIONARIES=1 on a disposable simulator to verify public setup")
        }
        let manager = DictionaryManager.shared
        // A clean launch installs the tutorial glossary before the tests run.
        // Keep it in place and refuse to touch any non-tutorial library.
        guard !manager.isImporting, !manager.isUpdating,
              manager.termDictionaries.allSatisfy({ $0.index.title == TutorialManga.glossaryTitle }),
              manager.frequencyDictionaries.isEmpty, manager.pitchDictionaries.isEmpty else {
            throw XCTSkip("Public setup verification requires a disposable simulator with no user dictionaries")
        }
        let welcome = manager.welcomeGlossary
        let root = try BookStorage.getAppDirectory().appendingPathComponent("Dictionaries")
        let config = root.appendingPathComponent("config.json")
        let previousConfig = try? Data(contentsOf: config)
        defer {
            if !manager.isImporting {
                for index in manager.termDictionaries.indices.reversed()
                    where manager.termDictionaries[index].index.title != TutorialManga.glossaryTitle {
                    manager.deleteDictionary(indexSet: IndexSet(integer: index), type: .term)
                }
                for index in manager.frequencyDictionaries.indices.reversed() {
                    manager.deleteDictionary(indexSet: IndexSet(integer: index), type: .frequency)
                }
                if let previousConfig { try? previousConfig.write(to: config, options: .atomic) }
                else if FileManager.default.fileExists(atPath: config.path) { try? FileManager.default.removeItem(at: config) }
                manager.loadDictionaries()
                manager.rebuildLookupQuery()
            }
        }

        var stage = "fetching JMdict index before interrupted-install fixture"
        do {
        let index = try await DictionaryDownloads.index(from: URL(string: "https://github.com/yomidevs/jmdict-yomitan/releases/latest/download/JMdict_english.json")!)
        stage = "seeding interrupted-install fixture"
        let interrupted = root.appendingPathComponent("Term").appendingPathComponent(index.title)
        try FileManager.default.createDirectory(at: interrupted, withIntermediateDirectories: true)
        try JSONEncoder().encode(index).write(to: interrupted.appendingPathComponent("index.json"))
        manager.loadDictionaries()
        XCTAssertTrue(DictionaryManager.termPaths(manager.termDictionaries).general.isEmpty)
        XCTAssertEqual(manager.welcomeGlossary, welcome)
        XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.path), "Interrupted native output must not suppress a retry")

        let completed = expectation(description: "Recommended dictionaries installed")
        completed.assertForOverFulfill = true
        var succeeded = false
        stage = "public recommended dictionary install"
        manager.importRecommendedDictionaries { success in succeeded = success; completed.fulfill() }
        await fulfillment(of: [completed], timeout: 300)
        XCTAssertFalse(manager.isImporting)
        guard !manager.isImporting else { return }
        XCTAssertTrue(succeeded, manager.errorMessage)
        XCTAssertEqual(DictionaryManager.termPaths(manager.termDictionaries).general.count, 1)
        XCTAssertEqual(manager.welcomeGlossary, welcome)
        XCTAssertTrue(manager.hasRecommendedDictionaries)
        XCTAssertEqual(manager.frequencyDictionaries.count, 1)
        let results = LookupEngine.shared.lookup("猫")
        XCTAssertTrue(results.contains { !Array($0.term.glossaries).isEmpty }, "Public setup must rebuild the usable shared query")
        XCTAssertTrue(results.contains { !Array($0.term.frequencies).isEmpty }, "Public setup must include frequency data")

        let paths = manager.termDictionaries.map(\.path) + manager.frequencyDictionaries.map(\.path)
        let retried = expectation(description: "Recommended dictionary retry completed")
        stage = "public recommended dictionary retry"
        manager.importRecommendedDictionaries { success in XCTAssertTrue(success, manager.errorMessage); retried.fulfill() }
        await fulfillment(of: [retried], timeout: 300)
        XCTAssertEqual(manager.termDictionaries.map(\.path) + manager.frequencyDictionaries.map(\.path), paths)
        } catch {
            Self.report(error, stage: stage)
        }
    }

    func testPublishedDefaultDictionariesDownloadImportAndLookup() async throws {
        guard ProcessInfo.processInfo.environment["HOSHI_TEST_LIVE_DICTIONARIES"] == "1" else {
            throw XCTSkip("Set HOSHI_TEST_LIVE_DICTIONARIES=1 on a disposable simulator to verify published dictionaries")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DictionaryLive.\(UUID())")
        defer {
            if FileManager.default.fileExists(atPath: root.path) { try? FileManager.default.removeItem(at: root) }
        }
        var installed: [(String, URL)] = []
        var stage = "starting published dictionary install"
        do {
        for (name, source) in [
            ("JMdict", "https://github.com/yomidevs/jmdict-yomitan/releases/latest/download/JMdict_english.json"),
            ("Jiten", "https://api.jiten.moe/api/frequency-list/index")
        ] {
            stage = "fetching \(name) index"
            let index = try await DictionaryDownloads.index(from: URL(string: source)!)
            stage = "downloading \(name) archive"
            let file = try await DictionaryDownloads.archive(from: try XCTUnwrap(URL(string: index.downloadUrl)))
            defer {
                if FileManager.default.fileExists(atPath: file.path) { try? FileManager.default.removeItem(at: file) }
            }
            let directory = root.appendingPathComponent(name)
            stage = "importing \(name) archive"
            let title = try DictionaryDownloads.importArchive(at: file, to: directory)
            XCTAssertEqual(title, index.title)
            installed.append((name, directory.appendingPathComponent(title)))
        }
        var query = DictionaryQuery()
        query.add_term_dict(std.string(try XCTUnwrap(installed.first { $0.0 == "JMdict" }).1.path(percentEncoded: false)))
        query.add_freq_dict(std.string(try XCTUnwrap(installed.first { $0.0 == "Jiten" }).1.path(percentEncoded: false)))
        let results = Array(query.query(std.string("猫")))
        XCTAssertTrue(results.contains { !Array($0.glossaries).isEmpty }, "JMdict must provide definitions for a real word")
        XCTAssertTrue(results.contains { !Array($0.frequencies).isEmpty }, "Jiten must provide frequency data for a real word")
        } catch {
            Self.report(error, stage: stage)
        }
    }

    private static func report(_ error: Error, stage: String, file: StaticString = #filePath, line: UInt = #line) {
        let cocoa = error as NSError
        var detail = "\(type(of: error)) \(cocoa.domain) code \(cocoa.code): \(cocoa.localizedDescription)"
        switch error {
        case DecodingError.keyNotFound(let key, _): detail += " Missing key: \(key.stringValue)."
        case DecodingError.typeMismatch(let type, let context):
            detail += " Expected \(type) at \(context.codingPath.map(\.stringValue).joined(separator: "."))."
        case DecodingError.dataCorrupted(let context): detail += " \(context.debugDescription)"
        default: break
        }
        // Exclude NSError.userInfo: URLSession may put expiring signed release URLs there.
        let message = "Dictionary live failure while \(stage): \(detail)"
        print(message)
        XCTFail(message, file: file, line: line)
    }
}

private actor DictionaryDownloadStub {
    struct Reply: Sendable { let status: Int; let body: Data }
    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []
    private(set) var files: [URL] = []
    init(_ replies: [Reply]) { self.replies = replies }
    func data(_ request: URLRequest) throws -> (Data, URLResponse) {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        let reply = replies.removeFirst()
        return (reply.body, HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
    func download(_ request: URLRequest) throws -> (URL, URLResponse) {
        let (body, response) = try data(request)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("CFNetworkDownload_\(UUID()).tmp")
        try body.write(to: file)
        files.append(file)
        return (file, response)
    }
}
