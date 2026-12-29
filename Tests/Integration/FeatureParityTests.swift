import XCTest
import EPUBKit
import SwiftUI
import WebKit
@testable import Sui_Manga

nonisolated final class FeatureParityTests: XCTestCase {
    func testUnchangedUnshelvedMetadataDoesNotCreateAShelfEdit() {
        let metadataStamp = "2026-09-10T15:00:00Z"
        let removalStamp = "2026-09-09T15:00:00Z"
        XCTAssertNil(remoteShelfPlacementStamp(shelfName: nil, shelfUpdatedAt: nil, metadataModifiedAt: metadataStamp))
        XCTAssertEqual(remoteShelfPlacementStamp(shelfName: "Reading", shelfUpdatedAt: nil, metadataModifiedAt: metadataStamp), metadataStamp)
        XCTAssertEqual(remoteShelfPlacementStamp(shelfName: nil, shelfUpdatedAt: removalStamp, metadataModifiedAt: metadataStamp), removalStamp)
    }
    @MainActor func testEncodedEpubResourcesAndNestedContentsResolveAgainstTheirDocument() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("epub-paths-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try makePathFixture(root)
        let document = try EPUBParser().parse(documentAt: root)
        let chapter = try XCTUnwrap(document.resourceURL(for: "Text/chapter%201+%2520.xhtml"))
        XCTAssertEqual(chapter.lastPathComponent, "chapter 1+%20.xhtml")
        XCTAssertTrue(FileManager.default.fileExists(atPath: chapter.path))
        XCTAssertEqual(document.resourceURL(for: "/OEBPS/Text/chapter%201+%2520.xhtml"), chapter)
        let toc = try XCTUnwrap(document.tableOfContents.subTable?.first)
        XCTAssertEqual(document.resourceURL(for: try XCTUnwrap(toc.item)), chapter)
        let rows = ChapterListViewModel(document: document, bookInfo: BookProcessor.process(document: document), currentIndex: 0).rows
        XCTAssertEqual(rows.map(\.spineIndex), [0])
        XCTAssertEqual(rows.first?.fragment, "見出し%20")
        XCTAssertEqual(SentenceReaderLoader.chapterSources(document: document).first?.url, chapter)
        XCTAssertGreaterThan(SentenceReaderLoader.segment(sources: SentenceReaderLoader.chapterSources(document: document)).chapters.first?.sentences.count ?? 0, 0)
        XCTAssertEqual(document.cover?.lastPathComponent, "cover 1.png")
    }

    @MainActor func testEPUBImportPublishesOnceAndProtectsExistingLibraryEntries() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let books = root.appendingPathComponent("Books")
        let source = root.appendingPathComponent("test.epub")
        try makePathFixture(source)
        let shelf = BookshelfViewModel()
        let occupied = books.appendingPathComponent("Path fixture")
        let neighbor = books.appendingPathComponent("Path fixture.epub")
        for folder in [occupied, neighbor] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([7]).write(to: folder.appendingPathComponent(FileNames.bookmark))
        }

        let imported = try await shelf.importEPUB(from: source, into: books)
        let added = try XCTUnwrap(imported)
        XCTAssertEqual(added.folder, "Path fixture-1")
        XCTAssertEqual(added.cover, "Books/Path fixture-1/cover 1.png")
        let installed = books.appendingPathComponent(try XCTUnwrap(added.folder))
        XCTAssertEqual(BookStorage.loadMetadata(root: installed), added)
        XCTAssertNotNil(BookStorage.loadBookInfo(root: installed))
        XCTAssertEqual(try BookStorage.loadEpub(installed).title, "Path fixture")
        let duplicate = try await shelf.importEPUB(from: source, into: books)
        XCTAssertNil(duplicate, "A duplicate must keep the existing copy.")
        for folder in [occupied, neighbor] {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(FileNames.bookmark)), Data([7]))
        }

        let manifest = source.appendingPathComponent("OEBPS/content.opf")
        let original = try String(contentsOf: manifest, encoding: .utf8)
        let shelves = books.appendingPathComponent(FileNames.shelves)
        try Data("[]".utf8).write(to: shelves)
        try original.replacingOccurrences(of: "Path fixture", with: "shelves.json")
            .write(to: manifest, atomically: true, encoding: .utf8)
        let reserved = try await shelf.importEPUB(from: source, into: books)
        XCTAssertEqual(reserved?.folder, "shelves.json-1")
        try original.replacingOccurrences(of: "Path fixture", with: "   ")
            .write(to: manifest, atomically: true, encoding: .utf8)
        do {
            _ = try await shelf.importEPUB(from: source, into: books)
            XCTFail("An empty title must fail before publication")
        } catch BookshelfActionError.missingTitle {}
        XCTAssertEqual(try Data(contentsOf: shelves), Data("[]".utf8))
    }

    /// Sync names a book's folder after its sync ID, so the title alone does not find it.
    @MainActor func testEPUBImportRecognizesASyncedCopyAndNeverSharesASyncID() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let books = root.appendingPathComponent("Books"), source = root.appendingPathComponent("test.epub")
        try makePathFixture(source)
        let shelf = BookshelfViewModel()
        let id = try XCTUnwrap(deriveSyncId("Path fixture", folderName: "Path fixture"))
        func install(_ type: ContentType) throws -> URL {
            let folder = books.appendingPathComponent("synced-\(type.rawValue)")
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try BookStorage.save(BookMetadata(title: "Path fixture", cover: nil, folder: folder.lastPathComponent,
                                              lastAccess: .now, contentType: type, syncId: id), inside: folder, as: FileNames.metadata)
            return folder
        }
        // The manga of the same name is another book, and must not share a reading position.
        let manga = try install(.mokuro)
        let imported = try await shelf.importEPUB(from: source, into: books)
        let added = try XCTUnwrap(imported)
        XCTAssertNotEqual(syncId(for: added), id)
        XCTAssertNotNil(syncId(for: added))
        try files.removeItem(at: books.appendingPathComponent(try XCTUnwrap(added.folder)))
        try files.removeItem(at: manga)
        _ = try install(.epub)
        let duplicate = try await shelf.importEPUB(from: source, into: books)
        XCTAssertNil(duplicate, "the synced copy is this book")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: books.path), ["synced-epub"])
    }

    @MainActor func testLargeConcurrentEPUBImportsKeepUIResponsiveAndPublishOnce() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let books = root.appendingPathComponent("Books")
        let source = root.appendingPathComponent("test.epub")
        try makePathFixture(source)
        let text = String(repeating: "<p>日本語を読みます。</p>", count: 20_000)
        try "<html><body>\(text)</body></html>".write(
            to: source.appendingPathComponent("OEBPS/Text/chapter 1+%20.xhtml"), atomically: true, encoding: .utf8)
        let shelf = BookshelfViewModel()
        var ticks = 0
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(2)) } catch { return }
                ticks += 1
            }
        }
        defer { monitor.cancel() }
        async let first = shelf.importEPUB(from: source, into: books)
        async let second = shelf.importEPUB(from: source, into: books)
        let results = try await [first, second].compactMap { $0 }
        XCTAssertGreaterThan(ticks, 1, "UI work must proceed while the chapter text is indexed")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(BookStorage.books(in: books).map(\.id), results.map(\.id))
        let folder = try XCTUnwrap(results.first?.folder)
        let info = try XCTUnwrap(BookStorage.loadBookInfo(root: books.appendingPathComponent(folder)))
        XCTAssertGreaterThan(info.characterCount, 100_000)
        XCTAssertTrue(files.fileExists(atPath: source.path))
    }

    func testEpubResourceContainmentRejectsTraversalAndSymlinks() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("epub-containment-\(UUID())", isDirectory: true)
        let root = parent.appendingPathComponent("book", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        try makePathFixture(root)
        let outside = parent.appendingPathComponent("outside.txt")
        try "private".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("OEBPS/linked.txt"), withDestinationURL: outside)
        let document = try EPUBParser().parse(documentAt: root)
        XCTAssertNil(document.resourceURL(for: "../../outside.txt"))
        XCTAssertNil(document.resourceURL(for: "%2e%2e/%2e%2e/outside.txt"))
        XCTAssertNil(document.resourceURL(for: "linked.txt"))
        XCTAssertNil(document.resourceURL(for: "file:///etc/passwd"))
        XCTAssertNil(document.resourceURL(for: "https://example.org/chapter.xhtml"))
        let container = root.appendingPathComponent("META-INF/container.xml")
        try "<container><rootfiles><rootfile full-path=\"../outside.txt\"/></rootfiles></container>".write(to: container, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try EPUBParser().parse(documentAt: root))
    }

    private func makePathFixture(_ root: URL) throws {
        let files = [
            "META-INF/container.xml": "<container><rootfiles><rootfile full-path=\"OEBPS/content.opf\"/></rootfiles></container>",
            "OEBPS/content.opf": """
            <package xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>Path fixture</dc:title><meta name="cover" content="cover"/></metadata><manifest>
            <item id="chapter" href="Text/chapter%201+%2520.xhtml" media-type="application/xhtml+xml"/>
            <item id="nav" href="Nav/toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="cover" href="Images/cover%201.png" media-type="image/png"/>
            </manifest><spine toc="nav"><itemref idref="chapter"/></spine></package>
            """,
            "OEBPS/Nav/toc.ncx": """
            <ncx><docTitle><text>Path fixture</text></docTitle><navMap><navPoint id="one"><navLabel><text>Chapter one</text></navLabel><content src="../Text/chapter%201+%2520.xhtml#%E8%A6%8B%E5%87%BA%E3%81%97%2520"/></navPoint></navMap></ncx>
            """,
            "OEBPS/Text/chapter 1+%20.xhtml": "<html><body><p id=\"見出し%20\">日本語を読みます。</p></body></html>",
            "OEBPS/Images/cover 1.png": "fixture"
        ]
        for (path, content) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    @MainActor func testAnkiRefreshKeepsSelectionAndOnlyExistingFields() {
        let result = AnkiManager.reconciledOptions(decks: ["Default", "Other", "Japanese"],
            noteTypes: [AnkiNoteType(name: "Basic", fields: ["Front"]), AnkiNoteType(name: "Lapis", fields: ["Expression", "Meaning"])],
            selectedDeck: "Japanese", selectedNoteType: "Lapis", mappings: ["Expression": "{expression}", "Removed": "old"])
        XCTAssertEqual(result.deck, "Japanese")
        XCTAssertEqual(result.model, "Lapis")
        XCTAssertEqual(result.mappings, ["Expression": "{expression}"])
    }
    @MainActor func testAnkiReplacementModelDoesNotInheritOldMappings() {
        let result = AnkiManager.reconciledOptions(decks: ["Default", "Japanese"],
            noteTypes: [AnkiNoteType(name: "New", fields: ["Expression"])], selectedDeck: "Gone",
            selectedNoteType: "Old", mappings: ["Expression": "old"])
        XCTAssertEqual(result.deck, "Japanese")
        XCTAssertEqual(result.model, "New")
        XCTAssertTrue(result.mappings.isEmpty)
    }
    @MainActor func testUpgradeReclaimsOnlyKnownModelDownloads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("Models")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let known = "Qwen3.5-2B-Q4_K_M.gguf"
        for name in [known, known + ".part", "my-model.gguf", "notes.txt"] {
            try Data([1]).write(to: directory.appendingPathComponent(name))
        }
        BookStorage.removeLegacyModelDownloads(in: root)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), ["my-model.gguf", "notes.txt"])
    }

    @MainActor func testFullScreenReadingModeKeepsSessionUntilReaderWindowDismissal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reader-lifetime-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try makePathFixture(root)
        let document = try EPUBParser().parse(documentAt: root)
        let log = UsageLog(directory: root.appendingPathComponent("usage"))
        let book = BookMetadata(title: "Lifetime fixture", cover: nil, folder: root.lastPathComponent,
                                lastAccess: .now, contentType: .epub, syncId: UUID().uuidString)
        let model = ReaderViewModel(book: book, document: document, rootURL: root,
            enableStatistics: true, autostartStatistics: true, showSentenceTranslations: false, usageLog: log)
        let syncId = try XCTUnwrap(syncId(for: book))
        HttpSyncActiveBooks.open(syncId)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let presenter = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        let readerWindow = ReaderWindow()
        defer {
            readerWindow.dismiss()
            model.stopTracking()
            HttpSyncActiveBooks.close(syncId)
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }
        let config = UserConfig()
        readerWindow.present(content: { ReaderView(viewModel: model).environment(config) }, onDismiss: {})
        try await waitUntil { readerWindow.lifetime?.onDismiss != nil }
        let lifetime = try XCTUnwrap(readerWindow.lifetime)
        let host = try XCTUnwrap(presenter.presentedViewController)

        // UIKit's full-screen presentation invokes the same presenting-view disappearance as
        // SwiftUI's fullScreenCover. Use the actual sentence view as the covering controller.
        func cover() -> UIViewController {
            let controller = UIHostingController(rootView: SentenceReaderView(book: book, document: document,
                coverURL: nil, bookmark: nil, backgroundColor: .white, foregroundColor: .black,
                usage: model.usage).environment(config))
            controller.modalPresentationStyle = .fullScreen
            return controller
        }
        let firstCover = cover()
        await withCheckedContinuation { continuation in
            host.present(firstCover, animated: false) { continuation.resume() }
        }
        let before = model.sessionStatistics.readingTime
        try await waitUntil { model.sessionStatistics.readingTime > before + 0.5 }
        XCTAssertFalse(lifetime.isClosed)
        XCTAssertTrue(HttpSyncActiveBooks.contains(syncId))
        model.usage?.record(.lookup, text: "during-cover", found: true)
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        try await waitUntil { model.isPaused }
        let pausedTime = model.sessionStatistics.readingTime
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(model.sessionStatistics.readingTime, pausedTime)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await waitUntil { !model.isPaused && model.sessionStatistics.readingTime > pausedTime + 0.5 }
        await withCheckedContinuation { continuation in
            firstCover.dismiss(animated: false) { continuation.resume() }
        }
        model.usage?.record(.lookup, text: "after-return", found: true)
        var events = await log.read().events
        XCTAssertFalse(events.contains { $0.type == .closed })
        XCTAssertEqual(events.filter { $0.type == .lookup }.compactMap(\.text), ["during-cover", "after-return"])

        // A shortcut can close ReaderWindow while the nested mode is still displayed.
        let secondCover = cover()
        await withCheckedContinuation { continuation in
            host.present(secondCover, animated: false) { continuation.resume() }
        }
        let dismissed = expectation(description: "reader and nested mode dismissed")
        readerWindow.dismiss { dismissed.fulfill() }
        await fulfillment(of: [dismissed], timeout: 5)
        try await waitUntil { !HttpSyncActiveBooks.contains(syncId) }
        XCTAssertTrue(lifetime.isClosed)
        XCTAssertFalse(model.isTracking)
        XCTAssertNil(presenter.presentedViewController)
        events = await log.read().events
        XCTAssertEqual(events.filter { $0.type == .closed }.count, 1)
        XCTAssertGreaterThan(ReadingStatisticsStore.reading(root: root).reduce(0) { $0 + $1.readingTime }, 0)
    }

    /// UIKit drops a reader presented while a sheet is closing. The shelf, and the Open In files
    /// waiting for the reader to close, must not go on treating it as open.
    @MainActor func testAReaderThatCouldNotBePresentedDoesNotCountAsOpen() async throws {
        let setting = UserDefaults.standard.object(forKey: ScreenAwake.settingKey)
        UserDefaults.standard.set(true, forKey: ScreenAwake.settingKey)
        ScreenAwake.reset()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let presenter = UIViewController(), sheet = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        let readerWindow = ReaderWindow()
        defer {
            readerWindow.dismiss()
            window.isHidden = true
            previous?.makeKeyAndVisible()
            UserDefaults.standard.set(setting, forKey: ScreenAwake.settingKey)
            ScreenAwake.reset()
        }
        await withCheckedContinuation { continuation in
            presenter.present(sheet, animated: false) { continuation.resume() }
        }
        sheet.dismiss(animated: true)
        readerWindow.present(content: { Text("Reader") }, onDismiss: {})
        try await waitUntil { presenter.presentedViewController == nil }
        try await waitUntil { !readerWindow.isPresenting }
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "no reader is open to keep the screen on")

        // While a sheet is still opening UIKit only delays the reader, which then is open.
        let opening = UIViewController()
        presenter.present(opening, animated: true)
        readerWindow.present(content: { Text("Reader") }, onDismiss: {})
        try await waitUntil { opening.presentedViewController != nil }
        XCTAssertTrue(readerWindow.isPresenting)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        let dismissed = expectation(description: "reader dismissed")
        readerWindow.dismiss { dismissed.fulfill() }
        await fulfillment(of: [dismissed], timeout: 5)
        try await waitUntil { !readerWindow.isPresenting }
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    @MainActor func testBothEpubReadersPreserveSharedTypographyRubyAndBaseText() async throws {
        let defaults = UserDefaults.standard
        let keys = ["selectedFont", "fontSize", "readerHideFurigana", "verticalWriting", "layoutAdvanced"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("epub-ruby-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = root.appendingPathComponent("chapter.html")
        try """
        <!doctype html><html lang="ja"><head><meta charset="utf-8"></head><body>
        <p id="fixture"><ruby id="example">例<rt>たと</rt></ruby>えば、<ruby>本<rt>ほん</rt></ruby>を読みます。</p>
        </body></html>
        """.write(to: chapter, atomically: true, encoding: .utf8)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; previous?.makeKeyAndVisible() }
        func findWebView(_ view: UIView) -> WKWebView? {
            if let webView = view as? WKWebView { return webView }
            return view.subviews.lazy.compactMap(findWebView).first
        }
        for paginated in [false, true] {
            for hidden in [false, true] {
                let config = UserConfig()
                config.selectedFont = "Hiragino Mincho ProN"
                config.fontSize = 26
                config.readerHideFurigana = hidden
                config.verticalWriting = false
                config.layoutAdvanced = false
                let bridge = WebViewBridge()
                bridge.updateState(url: chapter, progress: 0)
                var restored = false
                let content: AnyView
                if paginated {
                    content = AnyView(ReaderWebView(userConfig: config, viewSize: CGSize(width: 320, height: 480),
                        bridge: bridge, readAccessRoot: root, textColor: nil, sasayakiTextColor: .black,
                        sasayakiBackgroundColor: .yellow, onNextChapter: { false }, onPreviousChapter: { false },
                        onSaveBookmark: { _ in }, onInternalLink: { _ in false }, onInternalJump: { _ in },
                        onTextSelected: { _ in nil }, onTapOutside: {}, onPageTurn: {},
                        onRestoreCompleted: { restored = true }, onHighlightCreated: { _, _ in }))
                } else {
                    content = AnyView(ScrollReaderWebView(userConfig: config, viewSize: CGSize(width: 320, height: 480), bridge: bridge,
                        readAccessRoot: root, textColor: nil, sasayakiTextColor: .black,
                        sasayakiBackgroundColor: .yellow, onNextChapter: { false }, onPreviousChapter: { false },
                        onSaveBookmark: { _ in }, onInternalLink: { _ in false }, onInternalJump: { _ in },
                        onTextSelected: { _ in nil }, onTapOutside: {}, onScroll: {}, onProgressChanged: { _ in },
                        onRestoreCompleted: { restored = true }, onHighlightCreated: { _, _ in }))
                }
                let host = UIHostingController(rootView: content.frame(width: 320, height: 480))
                window.rootViewController = host
                window.makeKeyAndVisible()
                try await waitUntil { restored }
                let webView = try XCTUnwrap(findWebView(host.view))
                let result = try await webView.evaluateJavaScript("""
                    (() => {
                        const paragraph = document.getElementById('fixture');
                        const walker = window.hoshiSelection.createWalker(paragraph);
                        let base = '', node;
                        while (node = walker.nextNode()) base += node.textContent;
                        const style = getComputedStyle(document.body);
                        const rt = document.querySelector('#example rt');
                        return {base, font: style.fontFamily, size: style.fontSize, lineHeight: style.lineHeight,
                            ruby: getComputedStyle(document.getElementById('example')).display,
                            readings: document.querySelectorAll('rt').length,
                            readingHeight: rt ? rt.getBoundingClientRect().height : 0};
                    })()
                    """) as? [String: Any]
                let values = try XCTUnwrap(result)
                XCTAssertEqual(values["base"] as? String, "例えば、本を読みます。")
                XCTAssertTrue((values["font"] as? String)?.contains("Hiragino Mincho ProN") == true)
                XCTAssertEqual(values["size"] as? String, "26px")
                XCTAssertEqual(values["lineHeight"] as? String, "normal")
                XCTAssertEqual(values["ruby"] as? String, "ruby")
                XCTAssertEqual(values["readings"] as? Int, hidden ? 0 : 2)
                if !hidden { XCTAssertGreaterThan(values["readingHeight"] as? Double ?? 0, 0) }
                window.rootViewController = nil
            }
        }
    }

    /// A bare picture as a chapter has no reader script to answer a jump. The page then ignored
    /// scrolling past its end until another chapter was opened.
    @MainActor func testAJumpInsideAPictureChapterKeepsContinuousReadingAlive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("svg-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = root.appendingPathComponent("cover.svg")
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 10 10\"><rect width=\"10\" height=\"10\"/></svg>".utf8).write(to: chapter)
        let bridge = WebViewBridge(), config = UserConfig(), size = CGSize(width: 320, height: 480)
        bridge.updateState(url: chapter, progress: 0)
        var restored = false
        func content() -> AnyView {
            AnyView(ScrollReaderWebView(userConfig: config, viewSize: size, bridge: bridge, readAccessRoot: root, textColor: nil,
                sasayakiTextColor: .black, sasayakiBackgroundColor: .yellow, onNextChapter: { false }, onPreviousChapter: { false },
                onSaveBookmark: { _ in }, onInternalLink: { _ in false }, onInternalJump: { _ in }, onTextSelected: { _ in nil },
                onTapOutside: {}, onScroll: {}, onProgressChanged: { _ in }, onRestoreCompleted: { restored = true },
                onHighlightCreated: { _, _ in }).frame(width: size.width, height: size.height))
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), host = UIHostingController(rootView: content())
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await waitUntil { restored }
        func webView(in view: UIView) -> WKWebView? { (view as? WKWebView) ?? view.subviews.lazy.compactMap(webView(in:)).first }
        let page = try XCTUnwrap(webView(in: host.view))
        let coordinator = try XCTUnwrap(page.navigationDelegate as? ScrollReaderWebView.Coordinator)
        try await waitUntil { !coordinator.isRestoring }
        for command in [WebViewCommand.restoreProgress(0), .jumpToFragment("none")] {
            bridge.send(command)
            host.rootView = content()
            try await waitUntil { bridge.pendingCommands.isEmpty }
            try await waitUntil { !coordinator.isRestoring && page.scrollView.delegate === coordinator }
        }
    }

    @MainActor private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "Presentation/session state did not settle")
    }
}
