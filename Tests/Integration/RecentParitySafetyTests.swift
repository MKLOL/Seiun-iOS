import EPUBKit
import ImageIO
import XCTest
import UIKit
@testable import Sui_Manga

nonisolated final class RecentParitySafetyTests: XCTestCase {
    func testNumberedJapaneseBooksDoNotShareAnAndroidOrIOSPosition() async throws {
        func volume(_ title: String, id: String? = "1") -> BookMetadata {
            BookMetadata(title: title, cover: nil, folder: title, lastAccess: Date(), syncId: id)
        }
        let first = volume("青い空 1"), second = volume("赤い海 1")
        let expected = ["1_f3102cb9547218bf", "1_ca560d0e7d0b248b"]
        let books = [first, second]
        XCTAssertEqual(books.compactMap { deriveSyncId($0.title, folderName: $0.folder) }, expected)
        XCTAssertEqual(deriveSyncId("が 1", folderName: "が 1"), "1_67a4787534db2102")
        XCTAssertEqual(separatingLegacySyncIds(books).books.compactMap(\.syncId), expected)
        XCTAssertEqual(separatingLegacySyncIds([first]).books.first?.syncId, "1")
        XCTAssertEqual(syncId(for: volume("青い空 1", id: "server-key")), "server-key")
        XCTAssertEqual(deriveSyncId("Volume 1", folderName: "Volume 1"), "volume_1")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for book in books {
            let folder = root.appendingPathComponent(try XCTUnwrap(book.folder))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(book).write(to: folder.appendingPathComponent(FileNames.metadata))
        }
        let library = await HttpSyncLocalLibrary.scan(booksDirectory: root)
        XCTAssertEqual(Set(library.metadata.compactMap(\.syncId)), Set(expected))
    }

    /// Picking a folder imports every EPUB inside it, at any depth, and nothing else from it.
    func testAPickedFolderYieldsTheEpubsInsideItInNameOrder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("epub-folder-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("Library")
        for name in ["Series/Volume 10.epub", "Series/Volume 2.epub", "Other.EPUB", "notes.txt", "Series/cover.jpg", ".hidden/Secret.epub"] {
            let file = folder.appendingPathComponent(name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
        }
        let single = root.appendingPathComponent("Single.epub")
        try Data("x".utf8).write(to: single)
        let unpacked = root.appendingPathComponent("Unpacked.epub", isDirectory: true)
        try fm.createDirectory(at: unpacked.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        let found = BookshelfViewModel.epubs(in: [single, folder, unpacked])
        XCTAssertEqual(found.map(\.lastPathComponent), ["Single.epub", "Other.EPUB", "Volume 2.epub", "Volume 10.epub", "Unpacked.epub"])
        XCTAssertEqual(BookshelfViewModel.epubs(in: [root.appendingPathComponent("empty")]).count, 1, "a file that is not a folder is passed on as it is")
        try fm.createDirectory(at: root.appendingPathComponent("NoBooks"), withIntermediateDirectories: true)
        XCTAssertEqual(BookshelfViewModel.epubs(in: [root.appendingPathComponent("NoBooks")]), [])
    }

    @MainActor func testLocalAudioMigratesWithoutTakingAnkiConnectPortOrChangingUserProviders() throws {
        XCTAssertNotEqual(LocalFileServer.port, 8765)
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "audioSources")
        defer {
            if let saved { defaults.set(saved, forKey: "audioSources") }
            else { defaults.removeObject(forKey: "audioSources") }
        }
        let external = AudioSource(name: "Custom", url: "http://localhost:8765/my-service?term={term}")
        let original = AudioSource(name: "Offline", url: "http://localhost:8765/localaudio/get/?term={term}&reading={reading}", isEnabled: false)
        defaults.set(try JSONEncoder().encode([external, original]), forKey: "audioSources")
        let config = UserConfig()
        XCTAssertEqual(config.audioSources.map(\.url), [external.url, LocalFileServer.localAudioURL])
        XCTAssertEqual(config.audioSources.map(\.name), ["Custom", "Offline"])
        XCTAssertEqual(config.enabledAudioSources, [external.url])
        let stored = try XCTUnwrap(defaults.data(forKey: "audioSources"))
        XCTAssertEqual(try JSONDecoder().decode([AudioSource].self, from: stored).map(\.url), config.audioSources.map(\.url))
        defaults.set(try JSONEncoder().encode([UserConfig.localAudioSource, original, external]), forKey: "audioSources")
        XCTAssertEqual(UserConfig().enabledAudioSources, [LocalFileServer.localAudioURL, external.url])
        XCTAssertEqual(UserConfig().audioSources.count, 2)
    }

    func testAnkiRequiresAnExplicitSuccessfulEnvelopeAndHTTPStatus() throws {
        let url = URL(string: "http://127.0.0.1:8765")!
        let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        for body in ["{}", "[]", "{\"result\":42}", "{\"error\":null}", "{\"result\":42,\"error\":false}", "{\"result\":42,\"error\":\"failed\"}"] {
            XCTAssertThrowsError(try AnkiConnectResponse.result(data: Data(body.utf8), response: ok), body)
        }
        let body = Data("{\"result\":42,\"error\":null}".utf8)
        XCTAssertEqual(try AnkiConnectResponse.noteID(AnkiConnectResponse.result(data: body, response: ok)), 42)
        let failed = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
        XCTAssertThrowsError(try AnkiConnectResponse.result(data: body, response: failed))
        let sync = try AnkiConnectResponse.result(data: Data("{\"result\":null,\"error\":null}".utf8), response: ok)
        XCTAssertTrue(sync is NSNull, "Void actions still accept their documented null result.")
    }
    func testAnkiNeverReportsSuccessForMissingNotesOrMedia() throws {
        for value: Any in [NSNull(), true, false, -1, 0, 1.5, "123", 1e25] {
            XCTAssertThrowsError(try AnkiConnectResponse.noteID(value))
        }
        XCTAssertEqual(try AnkiConnectResponse.noteID(1_700_000_000_000 as Int64), 1_700_000_000_000)
        XCTAssertThrowsError(try AnkiConnectResponse.storedFilename(NSNull(), expected: "media.png"))
        XCTAssertThrowsError(try AnkiConnectResponse.storedFilename("other.png", expected: "media.png"))
        XCTAssertNoThrow(try AnkiConnectResponse.storedFilename("media.png", expected: "media.png"))
    }
    func testCancelledRestorePreservesExistingCollection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let live = root.appendingPathComponent("Books"), stage = root.appendingPathComponent("staging")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: live.appendingPathComponent("current"))
        try Data("replacement".utf8).write(to: stage.appendingPathComponent("new"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try replaceRestoredFolder(staging: stage, destination: live, fileManager: .default)
        }
        do { try await task.value; XCTFail("Cancelled restore must not publish staging.") }
        catch is CancellationError { }
        XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("current"), encoding: .utf8), "keep")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.appendingPathComponent("new").path))
    }
    func testFailedRestoreSwapRollsBackExistingCollection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let live = root.appendingPathComponent("Books")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: live.appendingPathComponent("current"))
        XCTAssertThrowsError(try replaceRestoredFolder(staging: root.appendingPathComponent("missing"), destination: live, fileManager: .default))
        XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("current"), encoding: .utf8), "keep")
    }
    /// Both backups are `.hoshi` files. One picked under the other heading must be refused,
    /// since restoring replaces the whole collection.
    func testABackupIsOnlyRestoredOverTheKindOfCollectionItHolds() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func staged(_ name: String, _ files: [String]) throws -> URL {
            let folder = root.appendingPathComponent(name)
            for file in files {
                let url = folder.appendingPathComponent(file)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if url.lastPathComponent == FileNames.metadata {
                    let book = url.deletingLastPathComponent()
                    let name = book.lastPathComponent
                    let metadata = BookMetadata(title: name, cover: nil, folder: name, lastAccess: .now)
                    try JSONEncoder().encode(metadata).write(to: url)
                    try writeBackupEPUB(in: book)
                } else if url.lastPathComponent == "index.json" {
                    let dictionary = url.deletingLastPathComponent()
                    let index = DictionaryIndex(title: dictionary.lastPathComponent, format: 3, revision: "1",
                                                isUpdatable: false, indexUrl: "", downloadUrl: "")
                    try JSONEncoder().encode(index).write(to: url)
                    for bank in [".hoshidicts_1", "blobs.bin", "hash.table"] {
                        try Data([1]).write(to: dictionary.appendingPathComponent(bank))
                    }
                } else {
                    try Data("{}".utf8).write(to: url)
                }
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }
        let books = try staged("books", ["Novel/metadata.json", "Novel/bookmark.json", "Manga/metadata.json", "shelves.json", ".reading_history/a/statistics.json"])
        let dictionaries = try staged("dictionaries", ["Term/JMdict/index.json", "Frequency/Jiten/index.json", "config.json"])
        let emptyLibrary = try staged("empty", ["shelves.json"])
        let unrelated = try staged("unrelated", ["notes/readme.txt", "photo.jpg"])
        // A book may be titled like a kind of dictionary.
        let bookNamedPitch = try staged("pitch", ["Pitch/metadata.json", "Pitch/bookmark.json", "Other/metadata.json"])
        XCTAssertTrue(backupMatches("Books", staging: bookNamedPitch, fileManager: .default))
        XCTAssertFalse(backupMatches("Dictionaries", staging: bookNamedPitch, fileManager: .default))
        XCTAssertEqual(MokuroImporter.sanitizeFileName(".hack//SIGN: 1"), "_hack__SIGN_ 1", "a leading dot would hide the book's folder")
        XCTAssertEqual(MokuroImporter.sanitizeFileName("..."), "___")
        XCTAssertEqual(MokuroImporter.sanitizeFileName("Vol. 1"), "Vol. 1")
        XCTAssertEqual(deriveSyncId(".hack//SIGN", folderName: MokuroImporter.sanitizeFileName(".hack//SIGN")), deriveSyncId(".hack//SIGN", folderName: ".hack__SIGN"))
        XCTAssertTrue(backupMatches("Books", staging: books, fileManager: .default))
        XCTAssertTrue(backupMatches("Dictionaries", staging: dictionaries, fileManager: .default))
        XCTAssertFalse(backupMatches("Books", staging: dictionaries, fileManager: .default), "dictionaries must not replace the library")
        XCTAssertFalse(backupMatches("Dictionaries", staging: books, fileManager: .default), "books must not replace the dictionaries")
        for folder in ["Books", "Dictionaries"] {
            XCTAssertFalse(backupMatches(folder, staging: emptyLibrary, fileManager: .default), "nothing to restore over \(folder)")
            XCTAssertFalse(backupMatches(folder, staging: unrelated, fileManager: .default), "an unrelated archive over \(folder)")
        }
    }

    func testRestoreRejectsIncompleteCollectionsBeforeReplacingAnything() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for kind in ["Term", "Pitch", "Frequency"] {
            try fm.createDirectory(at: root.appendingPathComponent(kind), withIntermediateDirectories: true)
        }
        XCTAssertFalse(backupMatches("Dictionaries", staging: root, fileManager: fm))
        let dict = root.appendingPathComponent("Term/Incomplete")
        try fm.createDirectory(at: dict, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dict.appendingPathComponent("index.json"))
        XCTAssertFalse(backupMatches("Dictionaries", staging: root, fileManager: fm))

        let books = root.appendingPathComponent("Books")
        let book = books.appendingPathComponent("Novel")
        try fm.createDirectory(at: book, withIntermediateDirectories: true)
        let metadata = book.appendingPathComponent(FileNames.metadata)
        try Data("{}".utf8).write(to: metadata)
        XCTAssertFalse(backupMatches("Books", staging: books, fileManager: fm))
        let valid = BookMetadata(title: "Novel", cover: nil, folder: "Novel", lastAccess: .now)
        try JSONEncoder().encode(valid).write(to: metadata)
        XCTAssertFalse(backupMatches("Books", staging: books, fileManager: fm), "Metadata alone is not a book.")
        let container = book.appendingPathComponent("META-INF/container.xml")
        try fm.createDirectory(at: container.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<container/>".utf8).write(to: container)
        XCTAssertFalse(backupMatches("Books", staging: books, fileManager: fm), "A container without a package is not a book.")
        try writeBackupEPUB(in: book)
        XCTAssertTrue(backupMatches("Books", staging: books, fileManager: fm))
        try fm.removeItem(at: book.appendingPathComponent("chapter.xhtml"))
        XCTAssertFalse(backupMatches("Books", staging: books, fileManager: fm), "Missing spine resource.")
        try writeBackupEPUB(in: book)
        let mismatched = BookMetadata(title: "Novel", cover: nil, folder: "Other", lastAccess: .now)
        try JSONEncoder().encode(mismatched).write(to: metadata)
        XCTAssertFalse(backupMatches("Books", staging: books, fileManager: fm))
    }

    private func write(_ files: [String: String], in root: URL) throws {
        for (path, content) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
        }
    }

    private func bookMetadata(_ title: String, folder: String, type: ContentType = .epub) throws -> String {
        var book = BookMetadata(title: title, cover: nil, folder: folder, lastAccess: .now, contentType: type)
        book.importedAt = "2026-01-01T00:00:00Z"
        return String(decoding: try JSONEncoder().encode(book), as: UTF8.self)
    }

    private func writeBackupEPUB(in root: URL) throws {
        try write([
            "META-INF/container.xml": #"<container><rootfiles><rootfile full-path="content.opf"/></rootfiles></container>"#,
            "content.opf": """
            <package xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>Novel</dc:title></metadata>
            <manifest><item id="one" href="chapter.xhtml" media-type="application/xhtml+xml"/>
            <item id="nav" href="toc.ncx" media-type="application/x-dtbncx+xml"/></manifest>
            <spine toc="nav"><itemref idref="one"/></spine></package>
            """,
            "toc.ncx": #"<ncx><docTitle><text>Novel</text></docTitle><navMap><navPoint id="first"><navLabel><text>One</text></navLabel><content src="chapter.xhtml"/></navPoint></navMap></ncx>"#,
            "chapter.xhtml": "<html><body><p>本</p></body></html>",
        ], in: root)
    }

    func testRestoreChecksEveryMangaPageAndKeepsIntactLiveCopies() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let books = root.appendingPathComponent("Books"), live = root.appendingPathComponent("Library")
        let pages = #"{"pages":[{"img_path":"images/1.jpg"},{"img_path":"images/2.jpg"},{"img_path":"images/3.jpg"}]}"#
        let manga = [
            "Manga/metadata.json": try bookMetadata("Manga", folder: "Manga", type: .mokuro),
            "Manga/mokuro.json": pages, "Manga/images/1.jpg": "one", "Manga/images/2.jpg": "two", "Manga/images/3.jpg": "three",
        ]
        try write(manga, in: books)
        try write(manga, in: live)
        XCTAssertTrue(backupMatches("Books", staging: books, fileManager: fm))
        for bad in ["invalid", "{}", #"{"pages":[{"img_path":"images/wrong.jpg"}]}"#] {
            try write(["Manga/mokuro.json": bad], in: books)
            XCTAssertFalse(backupMatches("Books", staging: books, fileManager: fm))
        }
        // The reader opens the other pages, so this is still worth restoring where nothing better exists.
        try write(["Manga/mokuro.json": pages, "Manga/images/2.jpg": ""], in: books)
        XCTAssertTrue(backupMatches("Books", staging: books, fileManager: fm))
        try fm.removeItem(at: books.appendingPathComponent("Manga/images/2.jpg"))
        XCTAssertTrue(backupMatches("Books", staging: books, fileManager: fm))
        try write(["Novel/metadata.json": try bookMetadata("Novel", folder: "Novel")], in: books)
        try writeBackupEPUB(in: books.appendingPathComponent("Novel"))
        XCTAssertTrue(backupMatches("Books", staging: books, fileManager: fm))
        let result = try prepareRestoredFolder("Books", staging: books, live: live, fileManager: fm)
        XCTAssertEqual(result.kept, ["Manga"])
        XCTAssertTrue(result.lost.isEmpty)
        XCTAssertEqual(try String(contentsOf: books.appendingPathComponent("Manga/images/2.jpg"), encoding: .utf8), "two")
    }

    /// A half-synced book has no metadata. One was enough for the restore to refuse the whole
    /// backup, which was only noticed when the backup was needed.
    func testABackupLeavesOutUnfinishedWorkAndCanBeRestored() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let books = root.appendingPathComponent("Books")
        let kept = [
            "Novel/metadata.json": try bookMetadata("Novel", folder: "Novel"),
            "Novel/.payload.sha256": "sha", "Manga/metadata.json": try bookMetadata("Manga", folder: "Manga", type: .mokuro),
            "Manga/\(FileNames.mokuro)": #"{"pages":[{"img_path":"images/1.jpg"}]}"#, "Manga/\(FileNames.mokuroImages)/1.jpg": "page",
            "shelves.json": "[]", ".reading_history/a/statistics.json": "[]",
        ]
        let left = [
            "Half/META-INF/container.xml": "<container/>", ".http-sync-downloads/1/payload.zip": "zip",
            "\(MokuroImporter.stagingPrefix)1/images/1.jpg": "page", ".hoshi-sync-import-1/metadata.json": "{}",
            ".hoshi-sync-update-1/metadata.json": "{}", ".hoshi-deleted-1/metadata.json": "{}",
        ]
        try writeBackupEPUB(in: books.appendingPathComponent("Novel"))
        try write(kept.merging(left) { first, _ in first }, in: books)
        try fm.createDirectory(at: books.appendingPathComponent("Novel/empty"), withIntermediateDirectories: true)
        func roundTrip(_ folder: String, _ directory: URL) throws -> (URL, Set<String>) {
            let archive = root.appendingPathComponent(BackupArchive.fileName(folder: folder))
            let staging = root.appendingPathComponent("restored-\(folder)")
            XCTAssertTrue(createBackup(of: directory, folder: folder, at: archive))
            try ArchiveExtractor.unzip(archive, to: staging)
            for ext in ["suimanga", "hoshi"] {
                let legacy = archive.deletingPathExtension().appendingPathExtension(ext)
                try fm.copyItem(at: archive, to: legacy)
                let legacyStaging = root.appendingPathComponent("restored-\(folder)-\(ext)")
                try ArchiveExtractor.unzip(legacy, to: legacyStaging)
                XCTAssertTrue(backupMatches(folder, staging: legacyStaging, fileManager: fm))
            }
            let paths = (fm.enumerator(atPath: staging.path)?.allObjects as? [String]) ?? []
            return (staging, Set(paths))
        }
        let (staging, paths) = try roundTrip("Books", books)
        for path in kept.keys { XCTAssertTrue(paths.contains(path), path) }
        XCTAssertTrue(paths.contains("Novel/empty"))
        for path in left.keys { XCTAssertFalse(paths.contains(path), path) }
        XCTAssertTrue(backupMatches("Books", staging: staging, fileManager: fm))
        let nothing = root.appendingPathComponent("no library")
        XCTAssertEqual(try prepareRestoredFolder("Books", staging: staging, live: nothing, fileManager: fm).lost, [])

        let dictionaries = root.appendingPathComponent("Dictionaries")
        let index = String(decoding: try JSONEncoder().encode(DictionaryIndex(title: "JMdict", format: 3, revision: "1",
                                                                            isUpdatable: false, indexUrl: "", downloadUrl: "")), as: UTF8.self)
        try write(["Term/JMdict/index.json": index, "Term/JMdict/.hoshidicts_1": "1", "Term/JMdict/blobs.bin": "1", "Term/JMdict/hash.table": "1",
                   "Term/\(DictionaryDownloads.stagingPrefix)1/index.json": index, "config.json": "{}"], in: dictionaries)
        try fm.createDirectory(at: dictionaries.appendingPathComponent("Pitch"), withIntermediateDirectories: true)
        let (restored, names) = try roundTrip("Dictionaries", dictionaries)
        XCTAssertTrue(names.isSuperset(of: ["Term/JMdict/index.json", "Term/JMdict/.hoshidicts_1", "config.json"]), "\(names)")
        XCTAssertFalse(names.contains { $0.contains(DictionaryDownloads.stagingPrefix) }, "\(names)")
        XCTAssertTrue(backupMatches("Dictionaries", staging: restored, fileManager: fm))
        XCTAssertFalse(createBackup(of: root.appendingPathComponent("missing"), folder: "Books", at: root.appendingPathComponent("none.seiun")))
    }

    func testRestoreRefusesToDropTheIntactEditionWhenAnEPUBAndMangaShareASyncID() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for damaged in [ContentType.mokuro, .epub] {
            let directory = root.appendingPathComponent(damaged.rawValue)
            let books = directory.appendingPathComponent("staging"), live = directory.appendingPathComponent("Books")
            for type in [ContentType.epub, .mokuro] {
                let folder = books.appendingPathComponent(type.rawValue)
                let book = BookMetadata(title: type.rawValue, cover: nil, folder: type.rawValue, lastAccess: .now,
                                        contentType: type, syncId: "shared")
                try write(["metadata.json": String(decoding: try JSONEncoder().encode(book), as: UTF8.self)], in: folder)
                if type == .epub { try writeBackupEPUB(in: folder) }
                else {
                    try write([FileNames.mokuro: #"{"pages":[{"img_path":"images/1.jpg"},{"img_path":"images/2.jpg"}]}"#,
                               "images/1.jpg": "one", "images/2.jpg": "two"], in: folder)
                }
                if type == damaged {
                    let copy = live.appendingPathComponent(type.rawValue)
                    try fm.createDirectory(at: live, withIntermediateDirectories: true)
                    try fm.copyItem(at: folder, to: copy)
                    try write(["note.txt": "intact"], in: copy)
                    try fm.removeItem(at: folder.appendingPathComponent(type == .epub ? "chapter.xhtml" : "images/2.jpg"))
                }
            }
            XCTAssertTrue(backupMatches("Books", staging: books, fileManager: fm))
            XCTAssertThrowsError(try prepareRestoredFolder("Books", staging: books, live: live, fileManager: fm))
            // Both editions must survive preparation. Active statistics cannot represent
            // this pair, so the final swap must stop before it changes the installed copy.
            XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: books.path)), ["epub", "mokuro"])
            XCTAssertTrue(fm.fileExists(atPath: books.appendingPathComponent("epub/chapter.xhtml").path))
            XCTAssertTrue(fm.fileExists(atPath: books.appendingPathComponent("mokuro/images/2.jpg").path))
            XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("\(damaged.rawValue)/note.txt"), encoding: .utf8), "intact")
        }
    }

    func testRestoreStopsBeforeReplacingConflictingBooks() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("live")
        let book = BookMetadata(title: "Novel", cover: nil, folder: "Story", lastAccess: .now, contentType: .epub, syncId: "story")
        try write(["Story/metadata.json": String(decoding: try JSONEncoder().encode(book), as: UTF8.self),
                   "Story/notes": "unchanged"], in: live)
        try writeBackupEPUB(in: live.appendingPathComponent("Story"))
        // A partial manga must never be silently substituted with an unrelated EPUB,
        // even where the folder name or UUID was reused.
        for reuseID in [false, true] {
            let staged = root.appendingPathComponent("staged-\(reuseID)")
            let manga = BookMetadata(id: reuseID ? book.id : UUID(), title: "Manga", cover: nil, folder: "Story",
                                     lastAccess: .now, contentType: .mokuro, syncId: "story")
            try write(["Story/metadata.json": String(decoding: try JSONEncoder().encode(manga), as: UTF8.self),
                       "Story/\(FileNames.mokuro)": #"{"pages":[{"img_path":"images/1.jpg"},{"img_path":"images/2.jpg"}]}"#,
                       "Story/images/1.jpg": "available"], in: staged)
            XCTAssertTrue(backupMatches("Books", staging: staged, fileManager: fm))
            XCTAssertThrowsError(try prepareRestoredFolder("Books", staging: staged, live: live, fileManager: fm))
            XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("Story/notes"), encoding: .utf8), "unchanged")
        }
    }

    func testRestoreStopsIfMissingMetadataWouldDiscardAnIntactManga() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let staged = root.appendingPathComponent("staged"), live = root.appendingPathComponent("Books")
        try write(["Novel/metadata.json": try bookMetadata("Novel", folder: "Novel"), "Manga/images/1.jpg": "partial"], in: staged)
        try writeBackupEPUB(in: staged.appendingPathComponent("Novel"))
        try write(["Manga/metadata.json": try bookMetadata("Manga", folder: "Manga", type: .mokuro),
                   "Manga/\(FileNames.mokuro)": #"{"pages":[{"img_path":"images/1.jpg"}]}"#,
                   "Manga/images/1.jpg": "intact"], in: live)
        XCTAssertTrue(backupMatches("Books", staging: staged, fileManager: fm))
        XCTAssertThrowsError(try prepareRestoredFolder("Books", staging: staged, live: live, fileManager: fm))
        XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("Manga/images/1.jpg"), encoding: .utf8), "intact")
    }

    func testHistoryOnlyArchiveRoundTripMergesBothEditionsAndKeepsTheLibrary() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let live = root.appendingPathComponent("Books")
        let old = #"{"title":"Novel","dateKey":"2026-12-10","readingTime":60,"lastStatisticModified":1}"#
        let current = #"{"title":"Novel","dateKey":"2026-12-10","readingTime":80,"lastStatisticModified":2}"#
        let other = #"{"title":"Novel","dateKey":"2026-12-11","readingTime":45,"lastStatisticModified":1}"#
        try write([
            ".reading_history/story/history.json": #"{"syncId":"story","title":"Manga","contentType":"mokuro"}"#,
            ".reading_history/story/statistics.json": #"[{"title":"Manga","dateKey":"2026-12-10","readingTime":600}]"#,
            ".reading_history/story/manga_statistics.json": #"[{"dateKey":"2026-12-10","charactersRead":30,"lastModified":1}]"#,
            ".reading_history/@editions/epub/story/history.json": #"{"syncId":"story","title":"Novel","contentType":"epub"}"#,
            ".reading_history/@editions/epub/story/statistics.json": "[\(old),\(other)]",
        ], in: source)
        try write([".reading_history/story/history.json": #"{"syncId":"story","title":"My novel","contentType":"epub","progress":0.75}"#,
                   ".reading_history/story/statistics.json": "[\(current)]",
                   "Saved/metadata.json": try bookMetadata("Saved", folder: "Saved"),
                   "Saved/bookmark.json": "unchanged", "shelves.json": "original"], in: live)
        try writeBackupEPUB(in: live.appendingPathComponent("Saved"))
        for iteration in 0...1 {
            if iteration == 1 { try write(["shelves.json": "[]"], in: source) }
            let archive = root.appendingPathComponent("books-\(iteration).seiun")
            let staging = root.appendingPathComponent("staging-\(iteration)")
            XCTAssertTrue(createBackup(of: source, folder: "Books", at: archive))
            try ArchiveExtractor.unzip(archive, to: staging)
            XCTAssertFalse(backupMatches("Books", staging: staging, fileManager: fm), "History must never authorize a shelf replacement")
            try await mergeHistoryBackup(staging: staging, live: live)
            let novel = live.appendingPathComponent(".reading_history/story")
            let manga = StatisticsHistory.alternate(novel, .mokuro)
            XCTAssertEqual(StatisticsHistory.info(novel)?.title, "My novel")
            XCTAssertEqual(StatisticsHistory.info(novel)?.progress, 0.75)
            XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: novel).map(\.readingTime), [80, 45])
            XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: manga).map(\.readingTime), [600])
            XCTAssertEqual(try ReadingStatisticsStore.strictText(root: manga).map(\.charactersRead), [30])
            XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("Saved/bookmark.json"), encoding: .utf8), "unchanged")
            XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("shelves.json"), encoding: .utf8), "original")
        }
    }

    func testHistoryBackupRejectsInvalidOrAmbiguousDataWithoutReplacingAnything() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("Books")
        let row = #"[{"title":"Book","dateKey":"2026-12-10","readingTime":5}]"#
        let descriptor = #"{"syncId":"story","contentType":"epub"}"#
        try write([".reading_history/story/history.json": descriptor, ".reading_history/story/statistics.json": row], in: live)
        let cancelled = root.appendingPathComponent("cancelled")
        try write([".reading_history/new/history.json": #"{"syncId":"new","contentType":"epub"}"#,
                   ".reading_history/new/statistics.json": row], in: cancelled)
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await mergeHistoryBackup(staging: cancelled, live: live)
        }
        do { try await operation.value; XCTFail("Cancelled restore was committed") }
        catch is CancellationError {}
        XCTAssertFalse(fm.fileExists(atPath: live.appendingPathComponent(".reading_history/new").path))
        try await mergeHistoryBackup(staging: cancelled, live: root.appendingPathComponent("fresh"))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("fresh/.reading_history/new/statistics.json").path))
        for (index, pair) in [(descriptor, "[]"), (descriptor, "malformed"), (#"{"syncId":"wrong"}"#, row),
                              (#"{"syncId":"story"}"#, row), (descriptor, #"[{"title":"Bad","dateKey":"never"}]"#)].enumerated() {
            let staging = root.appendingPathComponent("staged-\(index)")
            try write([".reading_history/story/history.json": pair.0, ".reading_history/story/statistics.json": pair.1], in: staging)
            do {
                try await mergeHistoryBackup(staging: staging, live: live)
                XCTFail("Unsafe merge for case \(index)")
            } catch {}
            XCTAssertEqual(try String(contentsOf: live.appendingPathComponent(".reading_history/story/statistics.json"), encoding: .utf8), row)
        }
    }

    func testHistoryBackupRejectsUntypedRowsForInstalledAndOrphanedEditions() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let stage = root.appendingPathComponent("stage")
        try write([".reading_history/story/history.json": #"{"syncId":"story"}"#,
                   ".reading_history/story/statistics.json": #"[{"title":"Old","dateKey":"2026-12-10","readingTime":45}]"#], in: stage)
        for orphan in [true, false] {
            let live = root.appendingPathComponent("books-\(orphan)")
            if orphan {
                try write([".reading_history/@editions/mokuro/story/history.json": #"{"syncId":"story","contentType":"mokuro"}"#], in: live)
            } else {
                let novel = BookMetadata(title: "Novel", cover: nil, folder: "Novel", lastAccess: .now, contentType: .epub, syncId: "story")
                try write(["Novel/metadata.json": String(decoding: try JSONEncoder().encode(novel), as: UTF8.self)], in: live)
                try writeBackupEPUB(in: live.appendingPathComponent("Novel"))
            }
            let before = try fm.subpathsOfDirectory(atPath: live.path).sorted()
            do {
                try await mergeHistoryBackup(staging: stage, live: live)
                XCTFail("An unknown edition must not be absorbed into a different book")
            } catch {}
            XCTAssertEqual(try fm.subpathsOfDirectory(atPath: live.path).sorted(), before)
        }
    }

    func testIncompleteRestoreRequiresConfirmationOfCurrentMissingItemsBeforeReplacingAnything() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for folder in ["Books", "Dictionaries"] {
            let live = root.appendingPathComponent(folder)
            let stage = root.appendingPathComponent("new-\(folder)")
            try write(["current": "intact"], in: live)
            try write(["incoming": "recovered"], in: stage)
            let missing = ["Damaged", "Missing"]
            for consent in [[], ["Damaged"], ["Another", "Missing"]] {
                XCTAssertFalse(try commitPreparedRestore(staging: stage, destination: live, missing: missing,
                                                        confirmedMissing: consent, fileManager: fm))
                XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("current"), encoding: .utf8), "intact")
                XCTAssertTrue(fm.fileExists(atPath: stage.appendingPathComponent("incoming").path))
            }
            XCTAssertTrue(try commitPreparedRestore(staging: stage, destination: live, missing: missing,
                                                   confirmedMissing: missing, fileManager: fm))
            XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("incoming"), encoding: .utf8), "recovered")
            XCTAssertFalse(fm.fileExists(atPath: live.appendingPathComponent("current").path))
            try write(["next": "complete"], in: stage)
            XCTAssertFalse(try commitPreparedRestore(staging: stage, destination: live, missing: [],
                                                    confirmedMissing: missing, fileManager: fm))
            XCTAssertTrue(try commitPreparedRestore(staging: stage, destination: live, missing: [],
                                                   confirmedMissing: [], fileManager: fm))
            XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("next"), encoding: .utf8), "complete")
        }
        let url = root.appendingPathComponent("copy.seiun")
        XCTAssertNil(BackupFileRevision(url))
        try Data("original".utf8).write(to: url)
        let selected = try XCTUnwrap(BackupFileRevision(url))
        XCTAssertEqual(selected, BackupFileRevision(url))
        try Data("replaced".utf8).write(to: url, options: .atomic)
        XCTAssertNotEqual(selected, BackupFileRevision(url))
    }

    func testRestoreKeepsCompleteSyncedEditionAfterBothFolderAndUUIDChanged() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("live"), stage = root.appendingPathComponent("stage")
        func manga(_ name: String, in parent: URL, title: String = "Story") throws {
            let book = BookMetadata(title: title, cover: nil, folder: name, lastAccess: .now, contentType: .mokuro, syncId: "shared")
            try write(["metadata.json": String(decoding: try JSONEncoder().encode(book), as: UTF8.self),
                       FileNames.mokuro: #"{"pages":[{"img_path":"images/1.jpg"},{"img_path":"images/2.jpg"}]}"#,
                       "images/1.jpg": "first"], in: parent.appendingPathComponent(name))
        }
        try manga("local-2", in: live)
        try write(["local-2/images/2.jpg": "last"], in: live)
        try manga("old", in: stage)
        let checked = try prepareRestoredFolder("Books", staging: stage, live: live, fileManager: fm)
        XCTAssertEqual(checked.kept, ["Story"])
        XCTAssertEqual(try String(contentsOf: stage.appendingPathComponent("local-2/images/2.jpg"), encoding: .utf8), "last")
        XCTAssertFalse(fm.fileExists(atPath: stage.appendingPathComponent("old").path))
        let changed = root.appendingPathComponent("different")
        try manga("old", in: changed, title: "Different story")
        XCTAssertThrowsError(try prepareRestoredFolder("Books", staging: changed, live: live, fileManager: fm))
        let ambiguous = root.appendingPathComponent("ambiguous")
        try manga("old", in: ambiguous)
        try manga("another", in: live)
        XCTAssertThrowsError(try prepareRestoredFolder("Books", staging: ambiguous, live: live, fileManager: fm))
    }

    func testRecognizedBooksMissingMetadataAreListedBeforeReplacement() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let stage = root.appendingPathComponent("stage")
        try write(["Novel/metadata.json": try bookMetadata("Novel", folder: "Novel"),
                   "Manga/\(FileNames.mokuro)": #"{"pages":[{"img_path":"images/1.jpg"}]}"#,
                   "Manga/images/1.jpg": "page"], in: stage)
        for name in ["Novel", "Older"] { try writeBackupEPUB(in: stage.appendingPathComponent(name)) }
        let checked = try prepareRestoredFolder("Books", staging: stage, live: root.appendingPathComponent("live"), fileManager: fm)
        XCTAssertEqual(checked.lost, ["Manga", "Older"])
    }

    func testOneDamagedItemDoesNotKeepTheOthersFromBeingRestored() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let books = root.appendingPathComponent("Books")
        try write([
            "Novel/metadata.json": try bookMetadata("Novel", folder: "Novel"),
            "Novel/bookmark.json": "{}", "broken/metadata.json": try bookMetadata("Broken novel", folder: "broken"),
            "same/metadata.json": try bookMetadata("Kept novel", folder: "same"), "moved/metadata.json": try bookMetadata("Moved novel", folder: "moved"),
            "garbled/metadata.json": "not json", "Half/content.opf": "<package/>", "__MACOSX/Novel/metadata.json": "{}",
            "shelves.json": "[]",
        ], in: books)
        try writeBackupEPUB(in: books.appendingPathComponent("Novel"))
        XCTAssertTrue(backupMatches("Books", staging: books, fileManager: fm))
        // The restore replaces this library. Books that are only damaged in the backup are safe.
        let library = root.appendingPathComponent("Library"), dictionaryLibrary = root.appendingPathComponent("Dictionary library")
        let renamed = try JSONDecoder().decode(BookMetadata.self, from: Data(contentsOf: books.appendingPathComponent("moved/metadata.json")))
        let here = BookMetadata(id: renamed.id, title: "Moved novel", cover: nil, folder: "moved here", lastAccess: .now, importedAt: "2026-01-01T00:00:00Z")
        try write([
            "same/metadata.json": try bookMetadata("Kept novel", folder: "same"), "same/highlights.json": "mine",
            "moved here/metadata.json": String(decoding: try JSONEncoder().encode(here), as: UTF8.self),
            "garbled/metadata.json": "also not json", "Only here/metadata.json": try bookMetadata("Only here", folder: "Only here"),
        ], in: library)
        for name in ["same", "moved here", "Only here"] { try writeBackupEPUB(in: library.appendingPathComponent(name)) }
        let result = try prepareRestoredFolder("Books", staging: books, live: library, fileManager: fm)
        XCTAssertEqual(result.lost, ["Broken novel", "garbled"])
        XCTAssertEqual(result.kept, ["Kept novel", "Moved novel"])
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: books.path)), ["Novel", "shelves.json", "same", "moved here"])
        XCTAssertEqual(try String(contentsOf: books.appendingPathComponent("same/highlights.json"), encoding: .utf8), "mine")
        XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent("same/highlights.json").path), "nothing is taken from the library before the swap")
        XCTAssertTrue(fm.fileExists(atPath: books.appendingPathComponent("Novel/bookmark.json").path))
        let imported = try JSONDecoder().decode(BookMetadata.self, from: Data(contentsOf: books.appendingPathComponent("Novel/metadata.json")))
        XCTAssertEqual(imported.title, "Novel")
        XCTAssertGreaterThan(try XCTUnwrap(imported.importedAt), "2026-12-01", "restoring counts as importing it now")

        let dictionaries = root.appendingPathComponent("Dictionaries")
        let index = String(decoding: try JSONEncoder().encode(DictionaryIndex(title: "JMdict", format: 3, revision: "1",
                                                                            isUpdatable: false, indexUrl: "", downloadUrl: "")), as: UTF8.self)
        try write(["Term/JMdict/index.json": index, "Term/JMdict/.hoshidicts_1": "1", "Term/JMdict/blobs.bin": "1",
                   "Term/JMdict/hash.table": "1", "Pitch/Cut/index.json": index, "Pitch/Kept/index.json": index, "__MACOSX/Term/x": ""], in: dictionaries)
        try write(["Pitch/Kept/index.json": index, "Pitch/Kept/.hoshidicts_1": "1", "Pitch/Kept/blobs.bin": "1", "Pitch/Kept/hash.table": "1"], in: dictionaryLibrary)
        XCTAssertTrue(backupMatches("Dictionaries", staging: dictionaries, fileManager: fm))
        let checked = try prepareRestoredFolder("Dictionaries", staging: dictionaries, live: dictionaryLibrary, fileManager: fm)
        XCTAssertEqual(checked.lost, ["Cut"])
        XCTAssertEqual(checked.kept, ["Kept"])
        XCTAssertTrue(fm.fileExists(atPath: dictionaries.appendingPathComponent("Pitch/Kept/blobs.bin").path))
        XCTAssertTrue(fm.fileExists(atPath: dictionaries.appendingPathComponent("Term/JMdict/index.json").path))
        XCTAssertFalse(fm.fileExists(atPath: dictionaries.appendingPathComponent("Pitch/Cut").path))
    }

    /// Many novels list a chapter that their archive never had. The reader opens the others.
    func testRestoreKeepsNovelsWithAMissingChapterUnlessThisDeviceHasAnIntactCopy() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        func novel(_ chapters: [String], note: String, in books: URL) throws {
            let folder = books.appendingPathComponent("Novel")
            try writeBackupEPUB(in: folder)
            try fm.removeItem(at: folder.appendingPathComponent("chapter.xhtml"))
            let package = try String(contentsOf: folder.appendingPathComponent("content.opf"), encoding: .utf8)
                .replacingOccurrences(of: "<spine toc=\"nav\">", with: "<spine toc=\"nav\"><itemref idref=\"two\"/>")
                .replacingOccurrences(of: "<manifest>", with: "<manifest><item id=\"two\" href=\"two.xhtml\" media-type=\"application/xhtml+xml\"/>")
            try write(["content.opf": package, "highlights.json": note, "metadata.json": try bookMetadata("Novel", folder: "Novel")], in: folder)
            try write(Dictionary(uniqueKeysWithValues: chapters.map { ($0, "<html><body><p>本</p></body></html>") }), in: folder)
        }
        let partial = ["chapter.xhtml"], whole = ["chapter.xhtml", "two.xhtml"]
        let cases: [(backup: [String], live: [String]?, note: String, kept: [String], lost: [String])] = [
            (partial, nil, "backup", [], []), (partial, partial, "backup", [], []), (partial, whole, "live", ["Novel"], []),
            (whole, partial, "backup", [], []), ([], partial, "live", ["Novel"], []), ([], nil, "", [], ["Novel"]),
        ]
        for (index, item) in cases.enumerated() {
            let books = root.appendingPathComponent("\(index)/Books"), live = root.appendingPathComponent("\(index)/Library")
            try novel(item.backup, note: "backup", in: books)
            if let chapters = item.live { try novel(chapters, note: "live", in: live) }
            XCTAssertEqual(backupMatches("Books", staging: books, fileManager: fm), !item.backup.isEmpty, "case \(index)")
            let result = try prepareRestoredFolder("Books", staging: books, live: live, fileManager: fm)
            XCTAssertEqual(result.kept, item.kept, "case \(index)")
            XCTAssertEqual(result.lost, item.lost, "case \(index)")
            let note = try? String(contentsOf: books.appendingPathComponent("Novel/highlights.json"), encoding: .utf8)
            XCTAssertEqual(note ?? "", item.note, "case \(index)")
        }
    }

    /// The reader leaves a missing page blank. A manga without one was left out of the restored library.
    func testRestoreKeepsAMangaWithAMissingPageUnlessThisDeviceHasAnIntactCopy() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        func manga(_ pages: [Int], note: String, in books: URL) throws {
            let folder = books.appendingPathComponent("Manga")
            let book = BookMetadata(title: "Manga", cover: nil, folder: "Manga", lastAccess: .now, contentType: .mokuro, syncId: "manga")
            try write(["metadata.json": String(decoding: try JSONEncoder().encode(book), as: UTF8.self), "note.txt": note,
                       FileNames.mokuro: #"{"pages":[{"img_path":"images/1.jpg"},{"img_path":"images/2.jpg"}]}"#], in: folder)
            try write(Dictionary(uniqueKeysWithValues: pages.map { ("images/\($0).jpg", "page") }), in: folder)
        }
        let cases: [(backup: [Int], live: [Int]?, note: String, kept: [String], lost: [String])] = [
            ([1], nil, "backup", [], []), ([1], [1, 2], "live", ["Manga"], []), ([1, 2], [1], "backup", [], []), ([], nil, "", [], ["Manga"]),
        ]
        for (index, item) in cases.enumerated() {
            let books = root.appendingPathComponent("\(index)/Books"), live = root.appendingPathComponent("\(index)/Library")
            try manga(item.backup, note: "backup", in: books)
            if let pages = item.live { try manga(pages, note: "live", in: live) }
            XCTAssertEqual(backupMatches("Books", staging: books, fileManager: fm), !item.backup.isEmpty, "case \(index)")
            let result = try prepareRestoredFolder("Books", staging: books, live: live, fileManager: fm)
            XCTAssertEqual(result.kept, item.kept, "case \(index)")
            XCTAssertEqual(result.lost, item.lost, "case \(index)")
            let note = try? String(contentsOf: books.appendingPathComponent("Manga/note.txt"), encoding: .utf8)
            XCTAssertEqual(note ?? "", item.note, "case \(index)")
        }
    }

    /// The word-audio database can be gigabytes. The old one was deleted before the new one was
    /// known to be readable.
    @MainActor func testAFailedCopyKeepsTheExistingFile() throws {
        let fm = FileManager.default, folder = "copy-\(UUID().uuidString)"
        let directory = try BookStorage.getAppDirectory().appendingPathComponent(folder)
        let source = fm.temporaryDirectory.appendingPathComponent(folder)
        defer { try? fm.removeItem(at: directory); try? fm.removeItem(at: source) }
        try Data("first".utf8).write(to: source)
        let installed = try BookStorage.copyFile(from: source, to: "\(folder)/android.db")
        XCTAssertEqual(try Data(contentsOf: installed), Data("first".utf8))
        try fm.removeItem(at: source)
        XCTAssertThrowsError(try BookStorage.copyFile(from: source, to: "\(folder)/android.db"))
        XCTAssertEqual(try? Data(contentsOf: installed), Data("first".utf8))
        try Data("second".utf8).write(to: source)
        try BookStorage.copyFile(from: source, to: "\(folder)/android.db")
        XCTAssertEqual(try Data(contentsOf: installed), Data("second".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path), ["android.db"])
        XCTAssertTrue(fm.fileExists(atPath: source.path), "the chosen file stays")
    }

    func testRecoverInterruptedBackupRestoresMissingFolderAndCleansOrphans() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // Crash after moving Books aside, before replacement moved into place.
        let movedBooks = root.appendingPathComponent(".hoshi-restore-Books-1111", isDirectory: true)
        try FileManager.default.createDirectory(at: movedBooks, withIntermediateDirectories: true)
        try Data("saved".utf8).write(to: movedBooks.appendingPathComponent("book.txt"))

        // Crash after replacement Dictionaries moved into place, leaving moved-aside orphan.
        let liveDicts = root.appendingPathComponent("Dictionaries", isDirectory: true)
        let movedDicts = root.appendingPathComponent(".hoshi-restore-Dictionaries-2222", isDirectory: true)
        try FileManager.default.createDirectory(at: liveDicts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: movedDicts, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: liveDicts.appendingPathComponent("dict.txt"))
        try Data("old".utf8).write(to: movedDicts.appendingPathComponent("old.txt"))

        // The history move lives inside Books and may also need recovery.
        let hidden = ".hoshi-restore-.reading_history-3333"
        try write(["\(hidden)/story/statistics.json": "retained"], in: movedBooks)
        recoverInterruptedBackupRestores(in: root)
        let restoredBooks = root.appendingPathComponent("Books")
        let history = restoredBooks.appendingPathComponent(".reading_history/story/statistics.json")
        XCTAssertEqual(try String(contentsOf: history, encoding: .utf8), "retained")
        // An interrupted cleanup keeps the committed history and discards only the old copy.
        try write(["\(hidden)/story/statistics.json": "orphaned"], in: restoredBooks)
        recoverInterruptedBackupRestores(in: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: restoredBooks.appendingPathComponent(hidden).path))
        XCTAssertEqual(try String(contentsOf: history, encoding: .utf8), "retained")

        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Books/book.txt"), encoding: .utf8), "saved")
        XCTAssertFalse(FileManager.default.fileExists(atPath: movedBooks.path))
        XCTAssertEqual(try String(contentsOf: liveDicts.appendingPathComponent("dict.txt"), encoding: .utf8), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: movedDicts.path))
        XCTAssertTrue(StorageCleanup.isAppTemporary("sui-dictionary-123"))
    }
}

nonisolated final class BookshelfUsabilityTests: XCTestCase {
    @MainActor func testMarkReadRestoresLastMangaPageAndPreservesEPUBSpineSemantics() throws {
        let directory = try BookStorage.getBooksDirectory()
        let mangaRoot = directory.appendingPathComponent("mark-read-manga-\(UUID())")
        let epubRoot = directory.appendingPathComponent("mark-read-epub-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: mangaRoot)
            try? FileManager.default.removeItem(at: epubRoot)
        }
        let shelf = BookshelfViewModel()
        for (root, type, info, finalIndex) in [
            (mangaRoot, ContentType.mokuro, BookInfo(characterCount: 200, chapterInfo: [:]), 199),
            (epubRoot, ContentType.epub, BookInfo(characterCount: 200, chapterInfo: [
                "first": .init(spineIndex: 2, currentTotal: 0, chapterCount: 100),
                "last": .init(spineIndex: 7, currentTotal: 100, chapterCount: 100)
            ]), 7)
        ] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let book = BookMetadata(title: "Mark read fixture", cover: nil, folder: root.lastPathComponent,
                                    lastAccess: .now, contentType: type, syncId: UUID().uuidString.lowercased())
            try BookStorage.save(book, inside: root, as: FileNames.metadata)
            try BookStorage.save(info, inside: root, as: FileNames.bookinfo)
            shelf.markRead(book: book)
            let bookmark = try XCTUnwrap(BookStorage.loadBookmark(root: root))
            XCTAssertEqual(bookmark.chapterIndex, finalIndex)
            XCTAssertEqual(bookmark.progress, 1)
            XCTAssertEqual(bookmark.characterCount, 200)
            let reopened = ReadingPositionRepository.shared.open(bookId: try XCTUnwrap(book.syncId), root: root)
            XCTAssertEqual(reopened.initialBookmark?.chapterIndex, finalIndex)
        }
    }

    @MainActor func testMangaRejectsEPUBOnlyActionsBeforeReadingSubtitles() async {
        let shelf = BookshelfViewModel()
        let manga = BookMetadata(title: "Manga", cover: nil, folder: nil, lastAccess: .now, contentType: .mokuro)
        do {
            _ = try await shelf.runSasayakiMatch(book: manga,
                srtURL: URL(fileURLWithPath: "/nonexistent/subtitles.srt"), searchWindow: 100)
            XCTFail("Manga must not be sent to the EPUB parser")
        } catch BookshelfActionError.epubRequired { }
        catch { XCTFail("Wrong failure: \(error)") }
    }

    @MainActor func testOpenInEPUBWaitsForTheCurrentMangaAndKeepsRemainingImports() async throws {
        let started = expectation(description: "Manga is still being read")
        let finished = expectation(description: "The second manga follows the failed EPUB")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first.cbz")
        let last = root.appendingPathComponent("last.cbz")
        let shelf = BookshelfViewModel(mangaImporter: MokuroImportWorker { source, _ in
            if source == first {
                started.fulfill()
                guard release.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            } else {
                XCTAssertEqual(source, last)
                finished.fulfill()
            }
            return BookMetadata(title: nil, cover: nil, folder: nil, lastAccess: .now, contentType: .mokuro)
        })
        shelf.importMangaBundles(result: .success([first]))
        await fulfillment(of: [started], timeout: 2)
        shelf.importInboxBook(root.appendingPathComponent("missing.epub"))
        XCTAssertEqual(shelf.importBooksProgress, "Importing 1 / 1...")
        shelf.importMangaBundles(result: .success([last]))
        XCTAssertEqual(shelf.importBooksProgress, "Importing 1 / 2...")
        XCTAssertFalse(shelf.shouldShowError)
        release.signal()
        await fulfillment(of: [finished], timeout: 3)
        let deadline = ContinuousClock.now + .seconds(2)
        while shelf.importBooksProgress != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(shelf.importBooksProgress)
        XCTAssertTrue(shelf.shouldShowError)
    }

    @MainActor func testSingleMangaImportShowsProgressWithoutBlockingMainActorAndQueuesLaterImports() async throws {
        let started = expectation(description: "Background import started")
        let imported = expectation(description: "All queued manga imported")
        imported.expectedFulfillmentCount = 3
        let release = DispatchSemaphore(value: 0)
        let first = URL(fileURLWithPath: "/fixture/first.cbz")
        let worker = MokuroImportWorker { source, _ in
            XCTAssertFalse(Thread.isMainThread, "Archive and image work must stay off the UI thread")
            if source == first { started.fulfill() }
            guard release.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            imported.fulfill()
            return BookMetadata(title: nil, cover: nil, folder: nil, lastAccess: .now, contentType: .mokuro)
        }
        let shelf = BookshelfViewModel(mangaImporter: worker)
        defer { for _ in 0..<3 { release.signal() } }
        shelf.importMangaBundles(result: .success([first]))
        XCTAssertEqual(shelf.importBooksProgress, "Importing 1 / 1...")
        await fulfillment(of: [started], timeout: 2)
        // These main-actor updates execute while the worker is deliberately blocked.
        shelf.importMangaBundles(result: .success([
            URL(fileURLWithPath: "/fixture/second.cbz"), URL(fileURLWithPath: "/fixture/third.cbz")
        ]))
        XCTAssertEqual(shelf.importBooksProgress, "Importing 1 / 3...")
        for _ in 0..<3 { release.signal() }
        await fulfillment(of: [imported], timeout: 3)
        let deadline = ContinuousClock.now + .seconds(2)
        while shelf.importBooksProgress != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(shelf.importBooksProgress)
        XCTAssertFalse(shelf.shouldShowError, shelf.errorMessage)
    }

    func testBackgroundMangaImportPublishesCompleteVolumeDeduplicatesAndPreservesExistingBookOnFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manga-import-\(UUID())")
        let source = root.appendingPathComponent("source"), books = root.appendingPathComponent("Books")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a3ioAAAAASUVORK5CYII="))
        for page in ["one.png", "two.png"] { try png.write(to: source.appendingPathComponent(page)) }
        let json = try JSONSerialization.data(withJSONObject: ["title": "Import fixture", "pages": [
            ["img_path": "one.png", "img_width": 1, "img_height": 1, "blocks": []],
            ["img_path": "two.png", "img_width": 1, "img_height": 1, "blocks": []]
        ]])
        try json.write(to: source.appendingPathComponent("fixture.mokuro"))
        let worker = MokuroImportWorker()
        let book = try await worker.importBundle(from: source, booksDirectory: books)
        let installed = books.appendingPathComponent(try XCTUnwrap(book.folder))
        XCTAssertEqual(try JSONDecoder().decode(BookMetadata.self,
            from: Data(contentsOf: installed.appendingPathComponent(FileNames.metadata))), book)
        XCTAssertEqual(try JSONDecoder().decode(BookInfo.self,
            from: Data(contentsOf: installed.appendingPathComponent(FileNames.bookinfo))).characterCount, 2)
        XCTAssertEqual(try MokuroBookParser().parse(bookRoot: installed).pages.count, 2)
        let again = try await worker.importBundle(from: source, booksDirectory: books)
        XCTAssertEqual(again.id, book.id)
        // Sync installs the same volume under its sync ID, where its title does not lead.
        let synced = books.appendingPathComponent("synced-volume")
        try FileManager.default.moveItem(at: installed, to: synced)
        var moved = BookMetadata(id: book.id, title: book.title, cover: book.cover, folder: "synced-volume",
                                 lastAccess: book.lastAccess, contentType: .mokuro, syncId: syncId(for: book))
        try JSONEncoder().encode(moved).write(to: synced.appendingPathComponent(FileNames.metadata))
        let recognized = try await worker.importBundle(from: source, booksDirectory: books)
        XCTAssertEqual(recognized.folder, "synced-volume")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: books.path), ["synced-volume"])
        // Another book holding that ID, here a novel, keeps it to itself.
        moved.contentType = .epub
        try JSONEncoder().encode(moved).write(to: synced.appendingPathComponent(FileNames.metadata))
        let separate = try await worker.importBundle(from: source, booksDirectory: books)
        XCTAssertNotNil(syncId(for: separate))
        XCTAssertNotEqual(syncId(for: separate), syncId(for: book))
        try FileManager.default.removeItem(at: books.appendingPathComponent(try XCTUnwrap(separate.folder)))
        try FileManager.default.moveItem(at: synced, to: installed)
        try JSONEncoder().encode(book).write(to: installed.appendingPathComponent(FileNames.metadata))
        try FileManager.default.removeItem(at: source.appendingPathComponent("two.png"))
        do {
            _ = try await worker.importBundle(from: source, booksDirectory: books)
            XCTFail("Missing source page must fail")
        } catch MokuroImportError.missingImage { }
        XCTAssertEqual(try Data(contentsOf: installed.appendingPathComponent("images/two.png")), png)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: books.path), [book.folder!],
                       "Only the complete volume is published; no staging directory survives")
    }

    @MainActor func testSharedBookCleanupPreservesPendingInboxAndOriginalFiles() throws {
        let files = FileManager.default
        let documents = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        try files.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: documents) }
        let book = inbox.appendingPathComponent("book.epub")
        let backup = inbox.appendingPathComponent("backup.apkg")
        let pending = inbox.appendingPathComponent("pending.cbz")
        let original = documents.appendingPathComponent("book.epub")
        let bytes = Data("shared file".utf8)
        for url in [book, backup, pending, original] { try bytes.write(to: url) }

        let shelf = BookshelfViewModel()
        shelf.clearConsumedInboxFile(book, documentsDirectory: documents)
        XCTAssertFalse(files.fileExists(atPath: book.path))
        XCTAssertEqual(try Data(contentsOf: backup), bytes)
        shelf.clearConsumedInboxFile(backup, documentsDirectory: documents)
        XCTAssertFalse(files.fileExists(atPath: backup.path))
        shelf.clearConsumedInboxFile(original, documentsDirectory: documents)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertEqual(try Data(contentsOf: pending), bytes)
    }

    @MainActor func testFailedSharedBookImportsKeepTheInboxSourceForRetry() async throws {
        let files = FileManager.default
        let documents = try XCTUnwrap(files.urls(for: .documentDirectory, in: .userDomainMask).first)
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        do { try files.createDirectory(at: inbox, withIntermediateDirectories: true) }
        catch { throw XCTSkip("On a device only iOS makes the Inbox folder.") }
        for ext in ["epub", "cbz", "zip", "apkg"] {
            let source = inbox.appendingPathComponent("incoming-\(UUID()).\(ext)")
            let bytes = Data("Unimported source".utf8)
            try bytes.write(to: source)
            defer { try? files.removeItem(at: source) }
            let shelf = BookshelfViewModel(mangaImporter: MokuroImportWorker { _, _ in
                if ext == "zip" { throw CancellationError() }
                throw CocoaError(.fileWriteOutOfSpace)
            })
            if ext == "apkg" {
                do {
                    try await shelf.importInboxAnkiBackup(source)
                    XCTFail("The incomplete backup should be rejected.")
                } catch AnkiManager.ColpkgError.invalidArchive {}
                XCTAssertEqual(try? Data(contentsOf: source), bytes)
                continue
            } else if ext == "epub" {
                shelf.importInboxBook(source)
            } else {
                shelf.importMangaBundles(result: .success([source]))
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while shelf.importBooksProgress != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNil(shelf.importBooksProgress)
            XCTAssertEqual(shelf.shouldShowError, ext != "zip", ext)
            XCTAssertEqual(try? Data(contentsOf: source), bytes, "Unconsumed \(ext) must survive for a retry.")
        }
    }

    @MainActor func testSharedMangaInboxSourceSurvivesUntilImportCompletesAndCleanupPreservesOtherFiles() async throws {
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        do { try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true) }
        catch { throw XCTSkip("On a device only iOS makes the Inbox folder.") }
        let source = inbox.appendingPathComponent("shared-manga-\(UUID()).cbz")
        let unrelated = inbox.appendingPathComponent("other-share-\(UUID()).cbz")
        let bytes = Data("Shared source fixture".utf8)
        try bytes.write(to: source)
        try bytes.write(to: unrelated)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: unrelated)
        }
        let started = expectation(description: "Shared source import started")
        let finished = expectation(description: "Shared source was read")
        let release = DispatchSemaphore(value: 0)
        let worker = MokuroImportWorker { url, _ in
            started.fulfill()
            guard release.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            finished.fulfill()
            return BookMetadata(title: nil, cover: nil, folder: nil, lastAccess: .now, contentType: .mokuro)
        }
        let shelf = BookshelfViewModel(mangaImporter: worker)
        defer { release.signal() }
        shelf.importMangaBundles(result: .success([source]))
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        release.signal()
        await fulfillment(of: [finished], timeout: 3)
        let deadline = ContinuousClock.now + .seconds(2)
        while shelf.importBooksProgress != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(shelf.importBooksProgress)
        XCTAssertFalse(shelf.shouldShowError, shelf.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), bytes)
    }
}

nonisolated final class MangaOCRTests: XCTestCase {
    @MainActor private func scans(in root: URL) throws -> URL {
        let source = root.appendingPathComponent("Volume 1.5")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 256), format: format).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 128, height: 256))
        }
        for name in ["pages/10.png", "pages/2.png", ".preview.png", "__MACOSX/cover.png"] {
            let file = source.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: file)
        }
        return source
    }

    @MainActor func testMokuroUsesMatchingVolumeAndNeverGuessesBetweenRepeatedFilenames() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("Series"), books = root.appendingPathComponent("Books")
        let worker = MokuroImportWorker()
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32))
        func page(_ color: UIColor) -> Data {
            renderer.pngData { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            }
        }
        let first = page(.white), second = page(.black)
        let sidecar = Data(#"{"pages":[{"img_path":"001.png","img_width":32,"img_height":32,"blocks":[]}]}"#.utf8)
        for (name, data) in [("vol2", second), ("vol1", first)] {
            let folder = source.appendingPathComponent(name)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent("001.png"))
            try sidecar.write(to: source.appendingPathComponent(name + ".mokuro"))
        }
        // Even a loose scan with the same name cannot displace the matching volume.
        let loose = source.appendingPathComponent("001.png")
        try second.write(to: loose)
        let book = try await worker.importBundle(from: source, booksDirectory: books)
        let installed = books.appendingPathComponent(try XCTUnwrap(book.folder))
        XCTAssertEqual(book.title, "vol1")
        XCTAssertEqual(try Data(contentsOf: installed.appendingPathComponent("images/001.png")), first)
        try files.removeItem(at: loose)

        let pageOne = source.appendingPathComponent("vol1/001.png")
        try files.removeItem(at: pageOne)
        do {
            _ = try await worker.importBundle(from: source, booksDirectory: books)
            XCTFail("A missing page cannot come from the adjacent volume")
        } catch MokuroImportError.missingImage(let path) { XCTAssertEqual(path, "001.png") }

        try first.write(to: pageOne)
        try files.moveItem(at: source.appendingPathComponent("vol1.mokuro"),
                           to: source.appendingPathComponent("book.mokuro"))
        do {
            _ = try await worker.importBundle(from: source, booksDirectory: books)
            XCTFail("Two equal path suffixes cannot identify a page")
        } catch MokuroImportError.missingImage(let path) { XCTAssertEqual(path, "001.png") }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: books.path), [installed.lastPathComponent])

        try files.removeItem(at: source.appendingPathComponent("vol2/001.png"))
        let fallback = try await worker.importBundle(from: source, booksDirectory: books)
        let fallbackRoot = books.appendingPathComponent(try XCTUnwrap(fallback.folder))
        XCTAssertEqual(try Data(contentsOf: fallbackRoot.appendingPathComponent("images/001.png")), first)
    }

    @MainActor func testMissingMokuroVolumeFolderCannotBorrowAnotherVolumesOnlyPage() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = try scans(in: root)
        let books = root.appendingPathComponent("Books")
        try files.moveItem(at: source.appendingPathComponent("pages"), to: source.appendingPathComponent("vol2"))
        let sidecar = Data(#"{"pages":[{"img_path":"2.png","img_width":128,"img_height":256,"blocks":[]}]}"#.utf8)
        for volume in ["vol1", "vol2"] {
            try sidecar.write(to: source.appendingPathComponent(volume + ".mokuro"))
        }
        let worker = MokuroImportWorker()
        do {
            _ = try await worker.importBundle(from: source, booksDirectory: books)
            XCTFail("The only matching page belongs to vol2, not vol1")
        } catch MokuroImportError.missingImage(let path) {
            XCTAssertEqual(path, "2.png")
        }
        XCTAssertFalse(files.fileExists(atPath: books.path))
        // Once the unrelated sidecar is gone this is an ordinary, unambiguous scan folder.
        try files.removeItem(at: source.appendingPathComponent("vol2.mokuro"))
        let book = try await worker.importBundle(from: source, booksDirectory: books)
        XCTAssertEqual(book.title, "vol1")
    }

    @MainActor func testCorrectedAndReorderedMokuroImportsKeepDistinctTextAndProgress() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = try scans(in: root)
        let books = root.appendingPathComponent("Books")
        let worker = MokuroImportWorker()
        func load(_ text: String, order: [Int] = [2, 10]) async throws -> BookMetadata {
            let pages = order.map { number -> [String: Any] in
                ["img_path": "pages/\(number).png", "img_width": 128, "img_height": 256,
                 "blocks": [["box": [1, 2, 40, 80], "lines": [number == 2 ? text : "次"]]]]
            }
            let data = try JSONSerialization.data(withJSONObject: ["title": "Series", "pages": pages])
            try data.write(to: source.appendingPathComponent("Series.mokuro"))
            return try await worker.importBundle(from: source, booksDirectory: books)
        }
        func installed(_ book: BookMetadata) throws -> URL {
            books.appendingPathComponent(try XCTUnwrap(book.folder))
        }
        let first = try await load("原文")
        let bookmark = Bookmark(chapterIndex: 1, progress: 1, characterCount: 2, lastModified: nil)
        try BookStorage.save(bookmark, inside: installed(first), as: FileNames.bookmark)
        let corrected = try await load("訂正")
        let reordered = try await load("訂正", order: [10, 2])
        let repeated = try await load("訂正")
        let repeatedOrder = try await load("訂正", order: [10, 2])
        XCTAssertEqual(repeated.id, corrected.id)
        XCTAssertEqual(repeatedOrder.id, reordered.id)
        let copies = [first, corrected, reordered]
        XCTAssertEqual(Set(copies.map(\.id)).count, 3)
        XCTAssertEqual(Set(copies.compactMap { syncId(for: $0) }).count, 3)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: books.path).count, 3)
        XCTAssertEqual(BookStorage.loadBookmark(root: try installed(first)), bookmark)
        for (book, expected) in zip(copies, [["原文", "次"], ["訂正", "次"], ["次", "訂正"]]) {
            let parsed = try MokuroBookParser().parse(bookRoot: installed(book))
            XCTAssertEqual(parsed.pages.compactMap { $0.textBoxes.first?.lines.first }, expected)
        }
    }

    @MainActor func testMangaCropRejectsOutgoingPageUntilTheNewSpreadLoads() async throws {
        let folder = "CropTurn-\(UUID())"
        let root = try BookStorage.getBooksDirectory().appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pages: [[String: Any]] = (0..<3).map { index in
            ["img_path": "\(index).png", "img_width": 400, "img_height": 600, "blocks": []]
        }
        try JSONSerialization.data(withJSONObject: ["pages": pages]).write(to: root.appendingPathComponent(FileNames.mokuro))
        let book = BookMetadata(title: folder, cover: nil, folder: folder, lastAccess: .now, contentType: .mokuro)
        let model = MangaReaderViewModel(metadata: book), controller = MangaWebViewController(), config = UserConfig()
        defer {
            model.cancelPreload()
            model.usage?.close()
            UserDefaults.standard.removeObject(forKey: "mangaTwoPage.\(book.id.uuidString)")
        }
        await model.load(controller: controller, userConfig: config, bookmarkRefresh: { _ in })
        XCTAssertEqual(model.pageCount, 3)
        func render() async {
            let loaded = expectation(description: "New HTML given to the page controller")
            model.renderCurrentPage(controller: controller, screenSize: CGSize(width: 900, height: 600),
                                    userConfig: config, onLoadToken: { _ in loaded.fulfill() })
            XCTAssertTrue(model.cropPages.isEmpty, "An outstanding render still has the previous document")
            await fulfillment(of: [loaded], timeout: 5)
        }
        await render()
        XCTAssertEqual(model.cropPages, 0..<1)
        let outgoing = controller.loadToken
        model.pageIndex = 1
        XCTAssertEqual(controller.loadToken, outgoing)
        XCTAssertTrue(model.cropPages.isEmpty, "The outgoing snapshot can still be on screen")
        await render()
        XCTAssertEqual(model.cropPages, 1..<2)

        model.isLandscape = true
        model.twoPageEnabled = true
        XCTAssertTrue(model.cropPages.isEmpty)
        await render()
        XCTAssertEqual(model.cropPages, 0..<2, "Either side of the loaded spread can be cropped")
        model.pageIndex = 2
        XCTAssertTrue(model.cropPages.isEmpty)
        await render()
        XCTAssertEqual(model.cropPages, 2..<3, "No phantom partner on a final unpaired page")
    }

    @MainActor func testMangaCropIgnoresDuplicateConfirmationAndLatePixelsAfterCancellation() async throws {
        let rect = MangaImageCropRect(left: 0, top: 0, right: 64, bottom: 64, pageIndex: 1)
        let image = AiChatImage(mimeType: "image/png", base64Data: "AA==")
        let stale = MangaScreenshotCropSession(page: 0, loadToken: 1)
        let started = expectation(description: "First crop is decoding")
        var hold: CheckedContinuation<Void, Never>?
        var deliveries: [Int] = []
        let first = try XCTUnwrap(stale.confirm {
            await withCheckedContinuation { hold = $0; started.fulfill() }
            // ImageIO can finish after the reader has already cancelled the crop.
            return (rect, image)
        } deliver: { _, _ in deliveries.append(1) })
        XCTAssertNil(stale.confirm(prepare: { (rect, image) }, deliver: { _, _ in deliveries.append(2) }))
        await fulfillment(of: [started], timeout: 3)
        let resume = try XCTUnwrap(hold)
        XCTAssertTrue(stale.preparing)
        stale.cancel()
        XCTAssertTrue(first.isCancelled)
        let current = MangaScreenshotCropSession(page: 0, loadToken: 2)
        let replacement = current.confirm(prepare: { (rect, image) }, deliver: { _, _ in deliveries.append(3) })
        await replacement?.value
        resume.resume()
        await first.value
        XCTAssertEqual(deliveries, [3])
        XCTAssertNil(stale.confirm(prepare: { (rect, image) }, deliver: { _, _ in XCTFail() }))
        XCTAssertNil(current.confirm(prepare: { (rect, image) }, deliver: { _, _ in XCTFail() }))
    }

    @MainActor func testMangaCropCanRetryAnEmptySelectionAndExportRealPixels() async throws {
        let session = MangaScreenshotCropSession(page: 0, loadToken: 1)
        let failed = session.confirm(prepare: { nil }, deliver: { _, _ in XCTFail() })
        await failed?.value
        XCTAssertTrue(session.failed)
        XCTAssertFalse(session.preparing)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80))
        try renderer.pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        }.write(to: url)
        let rect = MangaImageCropRect(left: 0, top: 0, right: 64, bottom: 32, pageIndex: 1)
        var result: AiChatImage?
        let retry = session.confirm {
            guard let image = await MangaScreenshotDecoder.shared.image(file: url, crop: rect) else { return nil }
            return (rect, image)
        } deliver: { crop, image in
            XCTAssertEqual(crop.pageIndex, 1, "A spread can select its second page")
            result = image
        }
        await retry?.value
        XCTAssertFalse(session.failed)
        XCTAssertFalse(session.preparing)
        let image = try XCTUnwrap(result)
        XCTAssertEqual(image.mimeType, "image/png")
        let bytes = try XCTUnwrap(Data(base64Encoded: image.base64Data))
        XCTAssertEqual(UIImage(data: bytes)?.size, CGSize(width: 64, height: 32))
    }

    func testMangaCropBoundsFullPageDecodeEvenForTinySelections() {
        func edge(_ w: Int, _ h: Int, _ cropWidth: Int, _ cropHeight: Int) -> Int {
            mangaScreenshotDecodeEdge(imageWidth: w, imageHeight: h, cropWidth: cropWidth, cropHeight: cropHeight)
        }
        XCTAssertEqual(edge(3_000, 4_000, 512, 512), 4_000, "Do not shrink an ordinary page for a bubble")
        XCTAssertEqual(edge(12_000, 16_000, 512, 512), 4_096)
        XCTAssertEqual(edge(16_000, 12_000, 32, 32), 4_096)
        XCTAssertEqual(edge(12_000, 16_000, 12_000, 16_000), 2_048)
        XCTAssertEqual(edge(12_000, 12_000, 12_000, 12_000), 2_000)
        XCTAssertEqual(edge(Int.max, Int.max, 32, 32), 4_096)
    }

    func testMangaCropRejectsOutOfRangeCoordinatesBeforeArithmetic() {
        let rect: [String: Any] = ["pageIndex": 0, "left": 10, "right": 42, "top": 0, "bottom": 32]
        XCTAssertEqual(parseMangaImageCropRect(rect)?.width, 32)
        for value in [NSNumber(value: Int.min), NSNumber(value: Double(Int.max)), NSNumber(value: Double.infinity)] {
            var invalid = rect
            invalid["right"] = value
            XCTAssertNil(parseMangaImageCropRect(invalid))
        }
        XCTAssertNil(normalizedMangaScreenshotCropRect(startX: 0, startY: 0, endX: .infinity, endY: 120,
                                                       containerWidth: 100, containerHeight: 100))
    }

    @MainActor func testScreenshotCropMatchesDisplayedPixelsForAllPhotoOrientations() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let raw = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 128, height: 64), format: format)
            .image { context in
                UIColor.black.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
                UIColor.white.setFill()
                context.fill(CGRect(x: 64, y: 0, width: 64, height: 64))
            }.cgImage)
        for orientation in 1...8 {
            let encoder = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(encoder, raw, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(encoder))

            // The right end of a landscape page, or the bottom of a portrait one.
            // In portrait this entire region is outside the raw image's height.
            let x = orientation < 5 ? 80 : 16, y = orientation < 5 ? 16 : 80
            let crop = MangaImageCropRect(left: x, top: y, right: x + 32, bottom: y + 32, pageIndex: 0)
            let data = try XCTUnwrap(cropMangaImageFilePng(imageFile: url, crop: crop), "EXIF \(orientation)")
            let image = try XCTUnwrap(UIImage(data: data)?.cgImage)
            XCTAssertEqual(image.width, 32)
            XCTAssertEqual(image.height, 32)
            let sample = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            sample.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let brightness = try XCTUnwrap(sample.data).load(as: UInt8.self)
            XCTAssertEqual(brightness > 127, [1, 4, 5, 6].contains(orientation), "EXIF \(orientation)")
        }
    }

    @MainActor func testScansUseNaturalPageOrderAndImageCoordinatesAfterConsent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try scans(in: root)
        let books = root.appendingPathComponent("Books")
        var asked = 0, pages: [Int] = []
        let book = try await MokuroImportWorker().importForShelf(from: source, booksDirectory: books, recognize: { image, mode in
            XCTAssertEqual(mode, .fast)
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(image.width, 128)
            return [
                MangaOCR.Line(text: " 日本語 ", bounds: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.125)),
                MangaOCR.Line(text: "縦書き", bounds: CGRect(x: 0.75, y: 0.125, width: 0.125, height: 0.5)),
                MangaOCR.Line(text: " ", bounds: CGRect(x: 0, y: 0, width: 1, height: 1))
            ]
        }, consent: {
            asked += 1
            return .fast
        }, progress: { page, total in
            XCTAssertEqual(total, 2)
            pages.append(page)
        })
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(pages, [1, 2])
        XCTAssertEqual(book.title, "Volume 1.5")
        let installed = books.appendingPathComponent(try XCTUnwrap(book.folder))
        let parsed = try MokuroBookParser().parse(bookRoot: installed)
        XCTAssertEqual(parsed.pages.map(\.imagePath), ["images/2.png", "images/10.png"])
        let page = try XCTUnwrap(parsed.pages.first)
        XCTAssertEqual([page.imageWidth, page.imageHeight], [128, 256])
        XCTAssertEqual(page.textBoxes.map(\.lines), [["日本語"], ["縦書き"]])
        let horizontal = try XCTUnwrap(page.textBoxes.first)
        XCTAssertEqual([horizontal.left, horizontal.top, horizontal.width, horizontal.height], [32, 96, 64, 32])
        XCTAssertEqual(page.textBoxes.map(\.vertical), [false, true])
        XCTAssertTrue(backupMatches("Books", staging: books, fileManager: .default))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.appendingPathComponent(FileNames.mokuro).path))
    }

    @MainActor func testAccurateAddsSmallTextFromOverlappingTilesWithoutDuplicatingPageResults() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let page = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 1024, height: 1024), format: format)
            .image { _ in }.cgImage)
        let read: MangaOCR.Recognizer = { image, _ in
            if image.width == 1024 {
                return [.init(text: "大きい", bounds: CGRect(x: 0.125, y: 0.5, width: 0.125, height: 0.125))]
            }
            return [.init(text: "小さい", bounds: CGRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2))]
        }
        let fast = try MangaOCR.lines(in: page, mode: .fast, recognize: read)
        XCTAssertEqual(fast.map(\.text), ["大きい"])
        let accurate = try MangaOCR.lines(in: page, mode: .accurate, recognize: read)
        XCTAssertEqual(accurate.map(\.text), ["大きい", "小さい", "小さい", "小さい"])
        XCTAssertEqual(Set(accurate.map(\.bounds.origin.x)), [0.125, 0.5])
        XCTAssertEqual(Set(accurate.map(\.bounds.origin.y)), [0.125, 0.5])
    }

    @MainActor func testImageOnlyArchiveCanBeReadWithoutRunningVision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try scans(in: root)
        let archive = root.appendingPathComponent("Scanned.cbz")
        var error: NSError?
        var copyFailure: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: .forUploading, error: &error) { zip in
            do { try FileManager.default.copyItem(at: zip, to: archive) }
            catch { copyFailure = error }
        }
        if let error { throw error }
        if let copyFailure { throw copyFailure }
        let books = root.appendingPathComponent("Books")
        let worker = MokuroImportWorker()
        let book = try await worker.importForShelf(from: archive, booksDirectory: books, recognize: { _, _ in
            XCTFail("OCR must be opt-in.")
            return []
        }, consent: { .images }, progress: { _, _ in })
        XCTAssertEqual(book.title, "Scanned")
        let installed = books.appendingPathComponent(try XCTUnwrap(book.folder))
        let parsed = try MokuroBookParser().parse(bookRoot: installed)
        XCTAssertEqual(parsed.pages.count, 2)
        XCTAssertTrue(parsed.pages.allSatisfy { $0.textBoxes.isEmpty })
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
    }

    @MainActor func testMoreDetailedReimportKeepsOldProgressAndDeduplicatesSubsequentImports() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try scans(in: root)
        let books = root.appendingPathComponent("Books")
        let worker = MokuroImportWorker()
        func load(_ mode: MangaOCR.Mode) async throws -> BookMetadata {
            try await worker.importForShelf(from: source, booksDirectory: books, recognize: { _, mode in
                [.init(text: mode == .fast ? "日" : "日本", bounds: CGRect(x: 0, y: 0, width: 0.5, height: 0.5))]
            }, consent: { mode }, progress: { _, _ in })
        }
        let original = try await load(.images)
        let originalRoot = books.appendingPathComponent(try XCTUnwrap(original.folder))
        let bookmark = originalRoot.appendingPathComponent("bookmark.json")
        let bytes = Data(#"{"progress":0.5}"#.utf8)
        try bytes.write(to: bookmark)
        let fast = try await load(.fast)
        let accurate = try await load(.accurate)
        let repeated = try await load(.accurate)
        XCTAssertNotEqual(original.id, fast.id)
        XCTAssertNotEqual(fast.id, accurate.id)
        XCTAssertEqual(accurate.id, repeated.id)
        XCTAssertEqual(try Data(contentsOf: bookmark), bytes)
        let installed = books.appendingPathComponent(try XCTUnwrap(accurate.folder))
        let parsed = try MokuroBookParser().parse(bookRoot: installed)
        XCTAssertEqual(parsed.pages.first?.textBoxes.first?.lines, ["日本"])
    }

    @MainActor func testExistingMokuroBypassesTheOfferAndPreservesTheOriginalText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try scans(in: root)
        let json = #"{"title":"Original","pages":[{"img_path":"pages/2.png","img_width":128,"img_height":256,"blocks":[{"box":[1,2,40,80],"lines":["原文"]}]}]}"#
        try Data(json.utf8).write(to: source.appendingPathComponent("Volume.mokuro"))
        let books = root.appendingPathComponent("Books")
        let book = try await MokuroImportWorker().importForShelf(from: source, booksDirectory: books,
            consent: { XCTFail("The provided text should win."); return .images },
            progress: { _, _ in XCTFail("No OCR should run.") })
        let installed = books.appendingPathComponent(try XCTUnwrap(book.folder))
        let parsed = try MokuroBookParser().parse(bookRoot: installed)
        XCTAssertEqual(parsed.pages.first?.textBoxes.first?.lines, ["原文"])
    }

    @MainActor func testShelfCancellationResolvesThePromptAndPreservesTheSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try scans(in: root)
        let shelf = BookshelfViewModel()
        shelf.importMangaBundles(result: .success([source]))
        let deadline = ContinuousClock.now + .seconds(5)
        while shelf.pendingOCRConfirmation == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(shelf.pendingOCRConfirmation, source)
        XCTAssertFalse(shelf.isRecognizingManga)
        shelf.cancelOCR()
        shelf.declineOCR() // A second dismissal must not resume the continuation again.
        while shelf.importBooksProgress != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(shelf.pendingOCRConfirmation)
        XCTAssertNil(shelf.importBooksProgress)
        XCTAssertFalse(shelf.shouldShowError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.appendingPathComponent("pages/2.png").path))
    }

    @MainActor func testCancellingBetweenPagesPublishesNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try scans(in: root)
        let books = root.appendingPathComponent("Books")
        let attempt = Task {
            try await MokuroImportWorker().importForShelf(from: source, booksDirectory: books, recognize: { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return []
            }, consent: { .accurate }, progress: { page, _ in XCTAssertEqual(page, 1) })
        }
        do { _ = try await attempt.value; XCTFail("A cancelled volume must not be installed.") }
        catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: books.path))
    }
}
