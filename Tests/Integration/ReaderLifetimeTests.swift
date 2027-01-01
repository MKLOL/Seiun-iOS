import EPUBKit
import ImageIO
import SwiftUI
import WebKit
import XCTest
import AVFoundation
@testable import Sui_Manga

nonisolated final class ReaderLifetimeTests: XCTestCase {
    @MainActor func testEPUBIllustrationPreviewBoundsPixelsOrientsAndPreservesOriginal() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        // A narrow test strip exercises the full edge limit without allocating a large scan.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let source = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 5120, height: 320), format: format)
            .image { context in
                UIColor.black.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 5120, height: 320))
            }.cgImage)
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, source, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let original = try Data(contentsOf: url)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await EPUBIllustrationPreview.shared.load(url)
        }
        let discarded = await cancelled.value
        XCTAssertNil(discarded)
        let result = await EPUBIllustrationPreview.shared.load(url)
        let image = try XCTUnwrap(result)
        XCTAssertEqual(image.height, 4096)
        XCTAssertEqual(image.width, 256)
        XCTAssertEqual(try Data(contentsOf: url), original, "Sharing must use the untouched original")
        try Data("unreadable page".utf8).write(to: url)
        let invalid = await EPUBIllustrationPreview.shared.load(url)
        XCTAssertNil(invalid)
    }

    @MainActor func testActualLoaderRedrawsAndTicksKeepOneUsageSessionUntilDismissal() async throws {
        let root = try BookStorage.getBooksDirectory().appendingPathComponent("reader-loader-\(UUID())", isDirectory: true)
        try makeBook(root)
        let log = UsageLog(directory: root.appendingPathComponent("usage"))
        let book = BookMetadata(title: "Loader lifetime", cover: nil, folder: root.lastPathComponent,
            lastAccess: .now, contentType: .epub, syncId: UUID().uuidString.lowercased())
        let config = UserConfig()
        config.statisticsAutostartMode = .on
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: AnyView(ReaderLoader(book: book, usageLog: log).environment(config)))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.rootView = AnyView(EmptyView())
            window.isHidden = true
            previous?.makeKeyAndVisible()
            HttpSyncActiveBooks.close(syncId(for: book))
            try? FileManager.default.removeItem(at: root)
        }
        try await waitUntil { await log.read().events.contains { $0.type == .started } }
        // Reconstruct the actual loader while its retained reader receives one-second ticks.
        // SwiftUI must retain its State even though new view values are supplied by the parent.
        for index in 0..<4 {
            config.readerShowProgressTop = index.isMultiple(of: 2)
            host.rootView = AnyView(ReaderLoader(book: book, usageLog: log).environment(config))
            try await Task.sleep(for: .milliseconds(600))
        }
        var events = await log.read().events
        XCTAssertEqual(events.filter { $0.type == .opened }.count, 1)
        XCTAssertEqual(events.filter { $0.type == .started }.count, 1)
        XCTAssertEqual(Set(events.compactMap(\.session)).count, 1)
        XCTAssertFalse(events.contains { $0.type == .closed })

        host.rootView = AnyView(EmptyView())
        try await waitUntil { await log.read().events.contains { $0.type == .closed } }
        events = await log.read().events
        XCTAssertEqual(events.filter { $0.type == .stopped }.count, 1)
        XCTAssertEqual(events.filter { $0.type == .closed }.count, 1)
        let count = events.count
        try await Task.sleep(for: .milliseconds(1100))
        let afterDismissal = await log.read().events
        XCTAssertEqual(afterDismissal.count, count)
    }

    @MainActor func testMangaSpreadUsageFollowsTheTouchedPageInsteadOfTheBookmark() async throws {
        let id = "manga-spread-" + UUID().uuidString.lowercased()
        let root = try BookStorage.getBooksDirectory().appendingPathComponent(id, isDirectory: true)
        let journal = ReadingPositionRepository.journalURL(id, in: ReadingPositionRepository.shared.directory)
        let book = BookMetadata(title: "Spread", cover: nil, folder: id, lastAccess: .now, contentType: .mokuro, syncId: id)
        let log = UsageLog(directory: root.appendingPathComponent("usage"))
        let model = MangaReaderViewModel(metadata: book, usageLog: log)
        defer {
            UserDefaults.standard.removeObject(forKey: "mangaTwoPage.\(book.id.uuidString)")
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: journal)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        let pages: [[String: Any]] = (0..<3).map { index in
            let block: [String: Any] = ["box": [20, 40, 120, 80], "lines": ["日本"], "font_size": 16]
            return ["img_path": "\(index).png", "img_width": 320, "img_height": 640, "blocks": [block]]
        }
        try JSONSerialization.data(withJSONObject: ["pages": pages]).write(to: root.appendingPathComponent(FileNames.mokuro))
        await model.load(controller: MangaWebViewController(), userConfig: UserConfig(), bookmarkRefresh: { _ in })
        model.twoPageEnabled = true
        model.isLandscape = true
        XCTAssertTrue(model.twoPageActive)
        for cursor in [0, 1] {
            model.pageIndex = cursor
            for touched in [0, 1] {
                let block = "p\(touched)b0"
                XCTAssertEqual(model.usagePage(for: block), touched + 1)
                let context = try XCTUnwrap(MangaWordContext(message: [
                    "mangaContext": ["id": block, "text": "日本", "offset": 0] as [String: Any]
                ]))
                let selection = SelectionData(text: "日本", sentence: "日本", rect: .zero, mangaWordContext: context)
                _ = await model.handleTextSelection(selection, maxResults: 4, scanLength: 16, isVertical: false, isFullWidth: false)
                XCTAssertEqual(model.pageIndex, cursor)
            }
            for unknown in [nil, "p0b", "p1b?", "p2b0"] as [String?] {
                XCTAssertEqual(model.usagePage(for: unknown), cursor + 1)
            }
        }
        model.isLandscape = false
        XCTAssertEqual(model.usagePage(for: "p0b0"), 2)
        model.isLandscape = true
        model.pageIndex = 2
        XCTAssertEqual(model.usagePage(for: "p3b0"), 3)
        model.usage?.close()
        let events = await log.read().events
        XCTAssertEqual(events.filter { $0.type == .lookup }.compactMap(\.page), [1, 2, 1, 2])
    }

    @MainActor func testMangaPreviewPausesOneSessionAndReleasesBookOnlyOnWindowDismissal() async throws {
        let id = "manga-preview-" + UUID().uuidString.lowercased()
        let root = try BookStorage.getBooksDirectory().appendingPathComponent(id, isDirectory: true)
        let journal = ReadingPositionRepository.journalURL(id, in: ReadingPositionRepository.shared.directory)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: journal)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let book = BookMetadata(title: "Preview", cover: nil, folder: id, lastAccess: .now, contentType: .mokuro, syncId: id)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 64)).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 64))
        }
        let pages: [[String: Any]] = try (0..<2).map { index in
            try image.write(to: root.appendingPathComponent("\(index).png"))
            let block: [String: Any] = ["box": [20, 40, 120, 80], "lines": ["日本"], "font_size": 16]
            return ["img_path": "\(index).png", "img_width": 320, "img_height": 640, "blocks": [block]]
        }
        try JSONSerialization.data(withJSONObject: ["pages": pages]).write(to: root.appendingPathComponent(FileNames.mokuro))
        let log = UsageLog(directory: root.appendingPathComponent("usage"))
        let model = MangaReaderViewModel(metadata: book, usageLog: log)
        let config = UserConfig()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let presenter = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        let reader = ReaderWindow()
        defer {
            reader.dismiss()
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }
        reader.present(content: { MangaReaderView(model: model).environment(config) }, onDismiss: {})
        try await waitUntil { reader.lifetime?.onDismiss != nil && model.statistics?.isTracking == true }
        let host = try XCTUnwrap(presenter.presentedViewController)
        let parsed = try XCTUnwrap(model.book)
        func preview() async -> UIViewController {
            let source = MangaTextPreviewSource(book: parsed, root: root, pageIndex: model.pageIndex)
            let controller = UIHostingController(rootView: MangaTextPreviewLauncher(source: source).environment(config))
            controller.modalPresentationStyle = .fullScreen
            await withCheckedContinuation { continuation in
                host.present(controller, animated: false) { continuation.resume() }
            }
            return controller
        }
        let first = await preview()
        try await waitUntil { model.statistics?.isTracking == false }
        XCTAssertTrue(HttpSyncActiveBooks.contains(id))
        model.suspendStatistics() // A background/foreground cycle while the preview is open.
        model.resumeStatistics()
        XCTAssertEqual(model.statistics?.isTracking, false)
        await withCheckedContinuation { continuation in
            first.dismiss(animated: false) { continuation.resume() }
        }
        try await waitUntil { model.statistics?.isTracking == true }
        model.navigate(.forward)
        XCTAssertEqual(model.sessionCharacters, 2)
        var events = await log.read().events
        XCTAssertEqual(events.filter { $0.type == .opened }.count, 1)
        XCTAssertFalse(events.contains { $0.type == .closed })
        XCTAssertEqual(events.filter { $0.type == .page }.compactMap(\.page), [2])

        // A shortcut can dismiss the whole reader with the preview still on screen.
        _ = await preview()
        let dismissed = expectation(description: "Reader and preview closed")
        reader.dismiss { dismissed.fulfill() }
        await fulfillment(of: [dismissed], timeout: 5)
        try await waitUntil { !HttpSyncActiveBooks.contains(id) }
        XCTAssertEqual(model.statistics?.isTracking, false)
        events = await log.read().events
        XCTAssertEqual(events.filter { $0.type == .closed }.count, 1)
        XCTAssertEqual(Set(events.compactMap(\.session)).count, 1)
    }

    @MainActor func testEPUBBookInfoChecksRestoredRangesAndKeepsReadableFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try OpenBook.write(["<p>春です。</p>"], to: root)
        let document = try EPUBParser().parse(documentAt: root)
        let original = BookProcessor.process(document: document)
        let path = try XCTUnwrap(original.chapterInfo.keys.first)
        XCTAssertGreaterThan(original.characterCount, 0)
        try BookStorage.save(original, inside: root, as: FileNames.bookinfo)
        XCTAssertEqual(BookStorage.loadBookInfo(root: root)?.characterCount, original.characterCount)
        let bookmark = Bookmark(chapterIndex: 0, progress: 1, characterCount: original.characterCount, lastModified: nil)
        try BookStorage.save(bookmark, inside: root, as: FileNames.bookmark)
        func save(total: Int, start: Int, count: Int) throws {
            let chapter = BookInfo.ChapterInfo(spineIndex: 0, currentTotal: start, chapterCount: count)
            let info = BookInfo(characterCount: total, chapterInfo: [path: chapter])
            try BookStorage.save(info, inside: root, as: FileNames.bookinfo)
        }
        for (total, start, count) in [(Int.min, 0, 0), (8, -1, 3), (8, 0, -1), (8, 5, 4), (Int.max, Int.max, 1)] {
            try save(total: total, start: start, count: count)
            XCTAssertNil(BookStorage.loadBookInfo(root: root))
        }
        func reader() -> ReaderViewModel {
            let book = BookMetadata(title: "Restored book", cover: nil, folder: root.lastPathComponent,
                                    lastAccess: .now, contentType: .epub)
            return ReaderViewModel(book: book, document: document, rootURL: root,
                enableStatistics: false, autostartStatistics: false, showSentenceTranslations: false,
                usageLog: UsageLog(directory: root.appendingPathComponent("usage")))
        }
        let fallback = reader()
        XCTAssertEqual(fallback.currentProgress, 1)
        XCTAssertEqual(fallback.currentCharacter, 0)
        XCTAssertEqual(fallback.currentChapterCount, 0)
        XCTAssertEqual(BookStorage.loadBookmark(root: root), bookmark)

        // The largest consistent range remains valid without rounding to 2^63.
        try save(total: Int.max, start: 0, count: Int.max)
        let largest = reader()
        XCTAssertEqual(largest.currentCharacter, Int.max)
        let sentences = ["春", "夏"].enumerated().map {
            ReaderSentence(spine: 0, start: $0.offset, length: 1, text: $0.element, paragraph: 0)
        }
        let progress = largest.sentenceProgress(for: SentenceBook(chapters: [
            SentenceChapter(chapterIndex: 0, title: nil, sentences: sentences)
        ]))
        XCTAssertEqual(progress.at(SentencePosition(chapter: 0, sentence: 1))?.characterCount, Int.max / 2)
        XCTAssertEqual(progress.endOf(SentencePosition(chapter: 0, sentence: 1))?.characterCount, Int.max)
    }

    @MainActor func testStaleEPUBBookmarkRecoversOnOpenAndNeverReplacesAReadableChapter() throws {
        let id = UUID().uuidString.lowercased()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let repository = ReadingPositionRepository.shared
        let journal = ReadingPositionRepository.journalURL(id, in: repository.directory)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: journal)
        }
        try OpenBook.write(["<p>春です。</p>", "<p>夏です。</p>"], to: root)
        let book = BookMetadata(title: "Stale bookmark", cover: nil, folder: id, lastAccess: .now, contentType: .epub, syncId: id)
        let time = Date()
        func bookmark(_ chapter: Int, _ sequence: Int) -> Bookmark {
            Bookmark(chapterIndex: chapter, progress: 0.75, characterCount: 6,
                     lastModified: time.addingTimeInterval(Double(sequence)))
        }
        try BookStorage.save(bookmark(99, 0), inside: root, as: FileNames.bookmark)
        let model = ReaderViewModel(book: book, document: try EPUBParser().parse(documentAt: root), rootURL: root,
                                    enableStatistics: false, autostartStatistics: false, showSentenceTranslations: false,
                                    usageLog: UsageLog(directory: root.appendingPathComponent("usage")))
        defer { model.finish() }
        model.start()
        model.loadOnOpen()
        XCTAssertEqual(model.index, 0)
        XCTAssertEqual(model.currentProgress, 0)
        XCTAssertEqual(model.bridge.chapterURL?.lastPathComponent, "chapter0.xhtml")
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.chapterIndex, 99, "Recovery must not manufacture a turn")
        model.handleRestoreCompleted()
        _ = repository.saveLegacy(bookId: id, root: root, bookmark: bookmark(1, 1))
        model.reloadAfterHttpBookmark()
        XCTAssertEqual(model.bridge.chapterURL?.lastPathComponent, "chapter1.xhtml")
        XCTAssertEqual(model.index, 1)
        let count = model.bridge.pendingCommands.count
        _ = repository.saveLegacy(bookId: id, root: root, bookmark: bookmark(99, 2))
        model.reloadAfterHttpBookmark()
        XCTAssertEqual(model.index, 1)
        XCTAssertEqual(model.currentProgress, 0.75)
        XCTAssertEqual(model.bridge.pendingCommands.count, count)
        XCTAssertFalse(model.isLoading)
    }

    @MainActor func testTextSkippedByALinkIsNotCountedAsRead() async throws {
        let root = try BookStorage.getBooksDirectory().appendingPathComponent("link-\(UUID())", isDirectory: true)
        try OpenBook.write(["<p>" + String(repeating: "日本語を読む。", count: 200) + "</p>"], to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        var book = BookMetadata(title: "Link", cover: nil, folder: root.lastPathComponent, lastAccess: .now, contentType: .epub)
        book.isBundledSample = true
        let model = ReaderViewModel(book: book, document: try EPUBParser().parse(documentAt: root), rootURL: root,
                                    enableStatistics: true, autostartStatistics: false, showSentenceTranslations: false,
                                    usageLog: UsageLog(directory: root.appendingPathComponent("usage")))
        defer { model.finish() }
        model.start()
        model.loadOnOpen()
        model.startTracking()
        model.isPaused = false
        try await Task.sleep(for: .milliseconds(20))
        model.saveBookmark(progress: 0.1)
        let read = model.sessionStatistics.charactersRead
        XCTAssertGreaterThan(read, 0)
        try await Task.sleep(for: .milliseconds(20))
        model.syncProgressAfterLinkJump(0.9)
        XCTAssertEqual(model.currentProgress, 0.9)
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.progress, 0.9)
        XCTAssertEqual(model.sessionStatistics.charactersRead, read)
        try await Task.sleep(for: .milliseconds(20))
        model.saveBookmark(progress: 1)
        XCTAssertGreaterThan(model.sessionStatistics.charactersRead, read, "reading goes on from there")
        XCTAssertLessThan(model.sessionStatistics.charactersRead, 2 * read + 5)
    }

    func testCountedTextHasNoEntityLeft() {
        XCTAssertEqual("<body><p>猫&#8217;s&ldquo;犬&rdquo;&#x732B;&hellip;&nbsp;&amp;amp</p></body>".filtered(), "猫s犬猫amp")
    }

    @MainActor func testMissingEPUBSpineFilesSkipToRealPagesOrOfferClose() async throws {
        let root = try BookStorage.getBooksDirectory().appendingPathComponent("spine-\(UUID())", isDirectory: true)
        try OpenBook.write(["<p>一</p>", "<p>二</p>", "<p>三</p>", "<p>四</p>"], to: root)
        var book = BookMetadata(title: "Missing pages", cover: nil, folder: root.lastPathComponent,
                                lastAccess: .now, contentType: .epub)
        book.isBundledSample = true
        defer { try? FileManager.default.removeItem(at: root) }
        for chapter in [0, 2] { try FileManager.default.removeItem(at: root.appendingPathComponent("chapter\(chapter).xhtml")) }
        let log = UsageLog(directory: root.appendingPathComponent("usage"))
        let reader = ReaderLoaderViewModel(book: book, usageLog: log)
        await reader.loadBook(userConfig: UserConfig())
        let model = try XCTUnwrap(reader.readerModel)
        model.loadOnOpen()
        XCTAssertEqual(model.bridge.chapterURL?.lastPathComponent, "chapter1.xhtml")
        XCTAssertTrue(model.nextChapter())
        XCTAssertEqual(model.index, 3)
        XCTAssertTrue(model.previousChapter())
        XCTAssertEqual(model.index, 1)
        XCTAssertFalse(model.previousChapter())
        XCTAssertTrue(model.jumpToLink(root.appendingPathComponent("chapter3.xhtml")))
        model.navigateBackwards()
        model.handleRestoreCompleted()
        XCTAssertEqual(model.index, 1)
        XCTAssertNil(model.backTarget)
        let forward = try XCTUnwrap(model.forwardTarget)
        let pending = model.bridge.pendingCommands.count
        XCTAssertFalse(model.jumpToLink(root.appendingPathComponent("chapter2.xhtml")))
        model.jumpToChapter(index: 2, fragment: "missing")
        model.jumpToChapter(index: Int.max)
        XCTAssertNil(model.backTarget)
        XCTAssertEqual(model.forwardTarget, forward)
        XCTAssertEqual(model.bridge.pendingCommands.count, pending)
        XCTAssertFalse(model.isLoading)
        model.navigateForwards()
        XCTAssertEqual(model.index, 3)
        model.finish()
        for chapter in [1, 3] { try FileManager.default.removeItem(at: root.appendingPathComponent("chapter\(chapter).xhtml")) }
        let unavailable = ReaderLoaderViewModel(book: book, usageLog: log)
        await unavailable.loadBook(userConfig: UserConfig())
        XCTAssertTrue(unavailable.loadFailed)
        XCTAssertNil(unavailable.readerModel)
    }

    @MainActor func testRapidEPUBLookupsRejectRemovedParentsAndPreserveAudioPause() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("epub-taps-\(UUID())", isDirectory: true)
        try makeBook(root)
        defer {
            DictionaryManager.shared.rebuildLookupQuery()
            try? FileManager.default.removeItem(at: root)
        }
        let archive = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Terms", withExtension: "zip", subdirectory: "dictionary-ranking"))
        let terms = try DictionaryDownloads.importArchive(at: archive, to: root)
        LookupEngine.shared.buildQuery(termPaths: [root.appendingPathComponent(terms)], freqPaths: [], pitchPaths: [])
        let book = BookMetadata(title: "Lookup fixture", cover: nil, folder: root.lastPathComponent, lastAccess: .now)
        let model = ReaderViewModel(book: book, document: try EPUBParser().parse(documentAt: root), rootURL: root,
                                    enableStatistics: false, autostartStatistics: false, showSentenceTranslations: false)
        let selection = SelectionData(text: "橋を渡る", sentence: "橋を渡る", rect: .zero)
        func tap(_ parent: UUID? = nil) async -> Int? {
            await model.handleTextSelection(selection, maxResults: 4, scanLength: 16, isVertical: false,
                                            isFullWidth: false, autoPause: true, parentID: parent)
        }
        model.wasPaused = true
        for _ in 0..<30 {
            let match = await tap()
            XCTAssertEqual(match, 1)
            XCTAssertEqual(model.popups.count, 1)
            XCTAssertTrue(model.wasPaused)
        }
        let parent = try XCTUnwrap(model.popups.first?.id)
        _ = await tap(parent)
        let child = try XCTUnwrap(model.popups.last?.id)
        _ = await tap(child)
        XCTAssertEqual(model.popups.count, 3)
        model.dismissPopup(child)
        XCTAssertEqual(model.popups.map(\.id), [parent])
        XCTAssertTrue(try XCTUnwrap(model.popups.first?.clearSelection))
        _ = await tap()
        let replacement = try XCTUnwrap(model.popups.first?.id)
        model.dismissPopup(parent)
        model.closeChildPopups(of: parent)
        let stale = await tap(parent)
        XCTAssertNil(stale)
        XCTAssertEqual(model.popups.map(\.id), [replacement])
        XCTAssertTrue(model.wasPaused)
        model.dismissPopup(replacement)
        XCTAssertTrue(model.popups.isEmpty)
        XCTAssertFalse(model.wasPaused)
        model.finish()
        let late = await tap()
        XCTAssertNil(late)
    }

    @MainActor func testEPUBAudiobookChapterTurnDropsOldCardsAndRejectsSelectionsDuringLoad() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "sasayakiAutoScroll")
        defaults.set(true, forKey: "sasayakiAutoScroll")
        defer { defaults.set(previous, forKey: "sasayakiAutoScroll") }
        let dictionary = FileManager.default.temporaryDirectory.appendingPathComponent("epub-audio-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dictionary, withIntermediateDirectories: true)
        defer {
            DictionaryManager.shared.rebuildLookupQuery()
            try? FileManager.default.removeItem(at: dictionary)
        }
        let archive = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Terms", withExtension: "zip", subdirectory: "dictionary-ranking"))
        let terms = try DictionaryDownloads.importArchive(at: archive, to: dictionary)
        LookupEngine.shared.buildQuery(termPaths: [dictionary.appendingPathComponent(terms)], freqPaths: [], pitchPaths: [])

        for continuous in [false, true] {
            let reader = try await OpenBook(chapters: ["<p>橋を渡る。駅に向かって歩く。</p>", "<p>次の章では朝から雨が降っている。</p>"],
                                            continuous: continuous, vertical: false, size: CGSize(width: 390, height: 760))
            defer { reader.close() }
            try await reader.listen(to: [(0, 0), (1, 0)])
            let page = try reader.page()
            // postMessage has no serializable result for async evaluateJavaScript.
            // An explicit marker also proves the early tap ran in the next document.
            let tap = """
                window.webkit.messageHandlers.textSelected.postMessage({selectionId: 37, text: '橋を渡る',
                    sentence: '橋を渡る。', normalizedOffset: 0, rect: {x: 20, y: 20, width: 20, height: 20}});
                window.epubLookupProbe = 37;
                """
            let posted = try await page.evaluateJavaScript("""
                window.hoshiSelection.highlightSelection = (count, id) => { window.highlighted = [count, id].join(':'); };
                \(tap)
                """) as? Int
            XCTAssertEqual(posted, 37)
            try await reader.settle("highlight for the tapped word") {
                try await page.evaluateJavaScript("window.highlighted || ''") as? String == "1:37"
            }
            let popup = try XCTUnwrap(reader.model.popups.first)
            XCTAssertEqual(popup.sasayakiCue?.chapterIndex, 0)
            // Deliver a selection while the replacement page is still hidden, before restore.
            page.configuration.userContentController.addUserScript(
                WKUserScript(source: tap, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            reader.read(sentence: 1)
            XCTAssertEqual(reader.model.index, 1)
            XCTAssertTrue(reader.model.popups.isEmpty)
            try await reader.shown()
            let probe = try await reader.page().evaluateJavaScript("window.epubLookupProbe || 0") as? Int
            XCTAssertEqual(probe, 37)
            if continuous {
                XCTAssertNil(try reader.scrollCoordinator().selectionTask)
            } else {
                XCTAssertNil(try reader.pageCoordinator().selectionTask)
            }
            XCTAssertFalse(reader.model.isLookingUp)
            XCTAssertTrue(reader.model.popups.isEmpty)
        }
    }

    @MainActor func testNativeDefinitionCallbacksIgnoreRemovedAndHiddenParents() async throws {
        func item() -> PopupItem {
            PopupItem(showPopup: true, currentSelection: nil, isVertical: false, isFullWidth: false, clearSelection: false)
        }
        let old = item(), root = item(), child = item()
        var cards = [old]
        var lookups = 0
        var closed: [Int] = []
        let stack = NativeDictionaryPopupStack(userConfig: UserConfig(),
            popups: Binding(get: { cards }, set: { cards = $0 }), screenSize: CGSize(width: 400, height: 800),
            onTextSelected: { _ in lookups += 1; return 1 }, onDismiss: { cards = [] },
            onCloseChildren: { closed.append($0) })
        let selection = SelectionData(text: "猫", sentence: "猫です", rect: .zero)
        cards = [root, child]
        stack.dismissPopup(old.id)
        let stale = await stack.select(selection, in: old.id)
        XCTAssertNil(stale)
        XCTAssertTrue(closed.isEmpty)
        XCTAssertEqual(cards.map(\.id), [root.id, child.id])
        stack.dismissPopup(child.id)
        XCTAssertEqual(cards.map(\.id), [root.id])
        XCTAssertTrue(try XCTUnwrap(cards.first?.clearSelection))
        let valid = await stack.select(selection, in: root.id)
        XCTAssertEqual(valid, 1)
        cards[0].showPopup = false
        let hidden = await stack.select(selection, in: root.id)
        XCTAssertNil(hidden)
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(closed, [0, 0])
    }

    @MainActor func testUnusedModelHasNoSessionAndSentenceAutostartUsesItsConfiguration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reader-start-\(UUID())", isDirectory: true)
        try makeBook(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = try EPUBParser().parse(documentAt: root)
        let log = UsageLog(directory: root.appendingPathComponent("usage"))
        let book = BookMetadata(title: "Start fixture", cover: nil, folder: root.lastPathComponent, lastAccess: .now)
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "statisticsAutostartMode")
        defer { defaults.set(previous, forKey: "statisticsAutostartMode") }
        defaults.set(StatisticsAutostartMode.pageturn.rawValue, forKey: "statisticsAutostartMode")
        let model = ReaderViewModel(book: book, document: document, rootURL: root,
            enableStatistics: true, autostartStatistics: false, showSentenceTranslations: false,
            statisticsAutostartMode: .off, usageLog: log)
        let unused = await log.read().events
        XCTAssertTrue(unused.isEmpty)
        model.start()
        model.start()
        model.beginSentenceMode()
        model.saveSentenceProgress(.init(chapterIndex: 0, progress: 0.5, characterCount: 5))
        XCTAssertFalse(model.isTracking, "A stale defaults value must not override the retained reader's mode")
        XCTAssertTrue(model.finish())
        XCTAssertFalse(model.finish())
        model.start()
        let events = await log.read().events
        XCTAssertEqual(events.filter { $0.type == .opened }.count, 1)
        XCTAssertEqual(events.filter { $0.type == .closed }.count, 1)
        XCTAssertFalse(events.contains { $0.type == .started })
    }

    @MainActor func testStatisticsDuplicateSaveDoesNotRewriteOrAnnounceAndPreservesOrigins() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reader-stats-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var row = Statistics.empty(title: "Fixture", day: "2026-11-08", device: ReadingDevice(id: "fixture", name: "Fixture"))
        row.readingTime = 10
        row.lastStatisticModified = 1
        let origin = UUID()
        let ownChange = expectation(forNotification: .readingStatisticsChanged, object: nil) { note in
            note.object as? URL == root && note.userInfo?["origin"] as? UUID == origin
        }
        try ReadingStatisticsStore.save([row], root: root, scheduleSync: false, origin: origin)
        await fulfillment(of: [ownChange], timeout: 1)
        let file = root.appendingPathComponent(FileNames.statistics)
        let before = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let duplicate = expectation(forNotification: .readingStatisticsChanged, object: nil) { $0.object as? URL == root }
        duplicate.isInverted = true
        try ReadingStatisticsStore.save([row], root: root, scheduleSync: false, origin: origin)
        await fulfillment(of: [duplicate], timeout: 0.1)
        XCTAssertEqual(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, before)
        let external = UUID()
        let externalChange = expectation(forNotification: .readingStatisticsChanged, object: nil) { note in
            note.object as? URL == root && note.userInfo?["origin"] as? UUID == external
        }
        row.readingTime = 20
        row.lastStatisticModified = 2
        try ReadingStatisticsStore.save([row], root: root, scheduleSync: false, origin: external)
        await fulfillment(of: [externalChange], timeout: 1)
        XCTAssertEqual(ReadingStatisticsStore.reading(root: root).first?.readingTime, 20)
    }

    func testDateCacheHandlesConcurrentZonesAndOffsetsAcrossDST() async {
        let date = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 00:00 UTC
        let correct = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<100 {
                group.addTask {
                    let east = index.isMultiple(of: 2)
                    let zone = TimeZone(secondsFromGMT: (east ? 14 : -11) * 3600)!
                    return ReaderDateFormatting.shared.dayKey(for: date, timeZone: zone) == (east ? "2026-01-01" : "2025-12-31")
                }
            }
            for await result in group where !result { return false }
            return true
        }
        XCTAssertTrue(correct)
        let eastern = TimeZone(identifier: "America/New_York")!
        XCTAssertEqual(ReaderDateFormatting.utcOffset(for: date, timeZone: eastern), "-05:00")
        XCTAssertEqual(ReaderDateFormatting.utcOffset(for: date.addingTimeInterval(180 * 86400), timeZone: eastern), "-04:00")
        XCTAssertEqual(ReaderDateFormatting.utcOffset(for: date, timeZone: TimeZone(secondsFromGMT: 19800)!), "+05:30")
        XCTAssertEqual(ReaderDateFormatting.utcOffset(for: date, timeZone: TimeZone(secondsFromGMT: 0)!), "+00:00")
    }

    /// A page lost while the reader cannot be seen is loaded again when it can, since a page that
    /// is not drawn never reports that it is ready. A page that keeps dying is not loaded forever.
    @MainActor func testALostPageIsLoadedAgainOnceItCanBeSeenAndNotWithoutEnd() {
        var time: TimeInterval = 100
        let recovery = LostPageRecovery(limit: 3, window: 30, clock: { time })
        XCTAssertFalse(recovery.becameVisible(), "nothing was lost")
        // Lost four times in the background: nothing is loaded there, however often it happens.
        for _ in 0..<4 { XCTAssertFalse(recovery.shouldReload(visible: false)) }
        XCTAssertTrue(recovery.becameVisible(), "one reload when the reader comes forward")
        XCTAssertFalse(recovery.becameVisible(), "and only one")
        // Lost in view: loaded again at once, up to the limit.
        XCTAssertTrue(recovery.shouldReload(visible: true))
        XCTAssertTrue(recovery.shouldReload(visible: true))
        XCTAssertFalse(recovery.shouldReload(visible: true), "a fourth load within the window")
        time += 10
        XCTAssertFalse(recovery.becameVisible(), "still within the window")
        // Later the reader comes forward again and the page gets another chance.
        time += 31
        XCTAssertTrue(recovery.becameVisible())
        XCTAssertFalse(recovery.becameVisible())
    }

    @MainActor private final class PagedReaderEvents {
        var restores = 0, saved: [Double] = [], chapterTurns = 0, pictures: [URL] = []
    }

    /// The real paged reader on one chapter file, in a visible window, with what it reports.
    @MainActor private final class PagedReader {
        let events: PagedReaderEvents
        let vertical: Bool
        let pageSize: Double
        private let root: URL
        private let window: UIWindow
        private let host: UIHostingController<AnyView>
        private let previous: UIWindow?
        private let content: (CGSize) -> AnyView

        init(document: String, progress: Double, files: [String: Data] = [:]) throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("reader-page-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for (name, data) in files { try data.write(to: root.appendingPathComponent(name)) }
            let chapter = root.appendingPathComponent("chapter.xhtml")
            try document.write(to: chapter, atomically: true, encoding: .utf8)
            // Either writing mode will do; the host's own preference is left as it is.
            let config = UserConfig(), events = PagedReaderEvents(), bridge = WebViewBridge()
            bridge.updateState(url: chapter, progress: progress)
            let size = CGSize(width: 390, height: 700)
            content = { size in AnyView(ReaderWebView(userConfig: config, viewSize: size, bridge: bridge, readAccessRoot: root, textColor: nil,
                sasayakiTextColor: .yellow, sasayakiBackgroundColor: .black,
                onNextChapter: { events.chapterTurns += 1; return false },
                onPreviousChapter: { events.chapterTurns += 1; return false },
                // As the reader's model does: the saved place is where a lost page is loaded again.
                onSaveBookmark: { events.saved.append($0); bridge.updateProgress($0) },
                onInternalLink: { _ in false }, onInternalJump: { _ in }, onTextSelected: { _ in nil },
                onTapOutside: {}, onPageTurn: {}, onRestoreCompleted: { events.restores += 1 },
                onHighlightCreated: { _, _ in }, onImageTapped: { events.pictures.append($0) }).frame(width: size.width, height: size.height)) }
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            previous = scene.windows.first(where: \.isKeyWindow)
            window = UIWindow(windowScene: scene)
            host = UIHostingController(rootView: content(size))
            window.rootViewController = host
            window.makeKeyAndVisible()
            self.root = root; self.events = events
            vertical = config.verticalWriting
            pageSize = Double(vertical ? size.height : size.width)
        }

        func close() {
            host.rootView = AnyView(EmptyView())
            window.isHidden = true
            previous?.makeKeyAndVisible()
            try? FileManager.default.removeItem(at: root)
        }

        func settle(_ description: String, _ condition: @escaping @MainActor () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("Timed out waiting for " + description)
        }

        func page() throws -> WKWebView {
            func webView(in view: UIView) -> WKWebView? {
                (view as? WKWebView) ?? view.subviews.lazy.compactMap(webView(in:)).first
            }
            return try XCTUnwrap(webView(in: host.view))
        }

        func coordinator() throws -> ReaderWebView.Coordinator {
            try XCTUnwrap(try page().navigationDelegate as? ReaderWebView.Coordinator)
        }

        func offset() async throws -> Double {
            let value = try await page().evaluateJavaScript(vertical ? "document.body.scrollTop" : "document.body.scrollLeft")
            return try XCTUnwrap(value as? Double)
        }

        func resize(_ size: CGSize) { host.rootView = content(size) }

        /// The reader's own swipe handler. It does not pass through hit-testing, so it also
        /// reaches a page that is hidden while it loads.
        func swipeForward() throws {
            let coordinator = try coordinator()
            if vertical { coordinator.handleSwipeRight(UISwipeGestureRecognizer()) } else { coordinator.handleSwipeLeft(UISwipeGestureRecognizer()) }
        }
    }

    /// The real reader, its model and its page on a book of made-up chapters, in a window whose
    /// size a test can change as a fold or a rotation does.
    @MainActor private final class OpenBook {
        let model: ReaderViewModel
        let root: URL
        private let config: UserConfig
        private let book: BookMetadata
        private let window: UIWindow
        private let host: UIHostingController<AnyView>
        private let previous: UIWindow?
        private static let settings = ["continuousMode", "verticalWriting", "fontSize", "readerHideFurigana", "selectedFont", "avoidPageBreak", "justifyText",
            "layoutHorizontalPadding", "layoutVerticalPadding", "layoutAdvanced", "lineHeight", "characterSpacing", "paragraphSpacing", "readerShowTitle"]
        private let savedSettings = OpenBook.settings.map { UserDefaults.standard.object(forKey: $0) }

        /// [root] reopens a book an earlier reader left there, at its saved place.
        init(chapters: [String] = [], reopening root: URL? = nil, continuous: Bool, vertical: Bool, size: CGSize, showsTitle: Bool = true) async throws {
            // A device names its temporary folder /private/var, and the book's parser shortens that to
            // /var in a chapter's address. WebKit then refuses the chapter for not being in the book's
            // folder. The library's own folder has the short name already.
            let folder = root ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("open-book-\(UUID())", isDirectory: true)
            if root == nil { try Self.write(chapters, to: folder) }
            self.root = folder
            // How a page looks must not depend on what an earlier test left behind.
            for key in Self.settings { UserDefaults.standard.removeObject(forKey: key) }
            UserDefaults.standard.set(continuous, forKey: "continuousMode")
            UserDefaults.standard.set(vertical, forKey: "verticalWriting")
            UserDefaults.standard.set(22, forKey: "fontSize")
            UserDefaults.standard.set(showsTitle, forKey: "readerShowTitle")
            ReaderPreferencesStore.shared.reset()
            config = UserConfig()
            book = BookMetadata(title: "Open book", cover: nil, folder: folder.lastPathComponent, lastAccess: .now, contentType: .epub)
            model = ReaderViewModel(book: book, document: try EPUBParser().parse(documentAt: folder), rootURL: folder,
                enableStatistics: false, autostartStatistics: false, showSentenceTranslations: false,
                usageLog: UsageLog(directory: folder.appendingPathComponent("usage")))
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            previous = scene.windows.first(where: \.isKeyWindow)
            window = UIWindow(windowScene: scene)
            let container = UIViewController()
            host = UIHostingController(rootView: AnyView(ReaderView(viewModel: model).environment(config)))
            container.addChild(host)
            host.view.frame = CGRect(origin: .zero, size: size)
            container.view.addSubview(host.view)
            host.didMove(toParent: container)
            window.rootViewController = container
            window.makeKeyAndVisible()
            try await shown()
        }

        static func write(_ chapters: [String], to root: URL) throws {
            let names = chapters.indices.map { "chapter\($0)" }
            var files = [
                "META-INF/container.xml": "<container><rootfiles><rootfile full-path=\"content.opf\"/></rootfiles></container>",
                "content.opf": "<package xmlns:dc=\"http://purl.org/dc/elements/1.1/\"><metadata><dc:title>Open book</dc:title></metadata><manifest>"
                    + names.map { "<item id=\"\($0)\" href=\"\($0).xhtml\" media-type=\"application/xhtml+xml\"/>" }.joined()
                    + "<item id=\"nav\" href=\"toc.ncx\" media-type=\"application/x-dtbncx+xml\"/></manifest><spine toc=\"nav\">"
                    + names.map { "<itemref idref=\"\($0)\"/>" }.joined() + "</spine></package>",
                "toc.ncx": "<ncx><docTitle><text>Open book</text></docTitle><navMap><navPoint id=\"first\"><navLabel><text>One</text></navLabel><content src=\"chapter0.xhtml\"/></navPoint></navMap></ncx>",
            ]
            for (name, body) in zip(names, chapters) {
                files[name + ".xhtml"] = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>x</title></head><body>\(body)</body></html>"
            }
            for (path, content) in files {
                let file = root.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: file, atomically: true, encoding: .utf8)
            }
            try BookStorage.save(BookProcessor.process(document: EPUBParser().parse(documentAt: root)), inside: root, as: FileNames.bookinfo)
        }

        func close(deletingBook: Bool = true) {
            model.finish()
            host.rootView = AnyView(EmptyView())
            window.isHidden = true
            previous?.makeKeyAndVisible()
            for (key, value) in zip(Self.settings, savedSettings) {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            ReaderPreferencesStore.shared.reset()
            if deletingBook { try? FileManager.default.removeItem(at: root) }
        }

        func settle(_ description: String, _ condition: @MainActor () async throws -> Bool) async throws {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                if try await condition() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("Timed out waiting for " + description)
        }

        /// Waits for a page that has finished opening, or taking its new size.
        func shown() async throws {
            try await settle("the page to be shown") {
                guard let page = self.webView(in: self.host.view), page.alpha == 1, !self.model.isLoading else { return false }
                return (page.navigationDelegate as? ScrollReaderWebView.Coordinator)?.isRestoring != true
            }
        }

        // WebKit finishes restoring before SwiftUI delivers allowsKeyboardPaging
        // to updateUIView. Wait for that update on each newly shown page.
        func pageArrow(_ input: String) async throws -> UIKeyCommand {
            var command: UIKeyCommand?
            try await settle("the paged reader to install its arrow commands") {
                command = try self.page().keyCommands?.first { $0.input == input && $0.modifierFlags.isEmpty }
                return command != nil
            }
            return try XCTUnwrap(command)
        }

        func setSize(_ size: CGSize) { host.view.frame = CGRect(origin: .zero, size: size) }

        /// Folds between two steps of the reader's own work: the page is told before this returns.
        func foldNow(_ size: CGSize) throws {
            setSize(size)
            host.view.layoutIfNeeded()
        }

        /// An audiobook that has read the first of these sentences, each given by its chapter and
        /// first character. The page follows the app's own player from here on.
        func listen(to sentences: [(chapter: Int, start: Int)]) async throws {
            let player: SasayakiPlayer = model.sasayakiPlayer
            let data = SasayakiMatchData(matches: sentences.enumerated().map { index, sentence in
                SasayakiMatch(id: "sentence\(index)", startTime: Double(index * 10), endTime: Double(index * 10 + 10), text: "",
                              chapterIndex: sentence.chapter, start: sentence.start, length: 12)
            }, unmatched: 0)
            player.matchData = data
            player.timeline = CueTimeline(match: data)
            player.player = AVPlayer()
            player.hasPlayedOnce = true
            let cues = try XCTUnwrap(player.cues(for: model.index))
            model.bridge.updateState(url: try XCTUnwrap(model.bridge.chapterURL), progress: model.currentProgress, sasayakiCues: cues)
            _ = try await page().evaluateJavaScript("hoshiReader.applySasayakiCues(\(cues)), 0")
            read(sentence: 0)
        }

        /// The audiobook reaches this sentence.
        func read(sentence index: Int) {
            model.sasayakiPlayer.currentTime = Double(index * 10 + 2)
            model.sasayakiPlayer.delay = 0
            deliver()
        }

        /// Sends the page a command at once, as a change that SwiftUI observes does.
        func send(_ command: WebViewCommand) {
            model.bridge.send(command)
            deliver()
        }

        func deliver() {
            model.isLoading.toggle()
            model.isLoading.toggle()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
        }

        /// What the reader counts its page's layouts with.
        func layout() throws -> Int {
            let delegate = try page().navigationDelegate
            return try XCTUnwrap((delegate as? ReaderWebView.Coordinator)?.layout ?? (delegate as? ScrollReaderWebView.Coordinator)?.layout)
        }

        func resize(_ size: CGSize) async throws {
            // Safe areas can keep the page narrower than the window, so wait for any other size.
            let before = try page().bounds.size
            setSize(size)
            try await settle("the page to take its new size") {
                self.host.view.layoutIfNeeded()
                return self.webView(in: self.host.view).map { $0.bounds.size != before } ?? false
            }
            try await shown()
        }

        /// What the page shows: its text, how it is broken into pages and where it stands.
        func appearance() async throws -> String {
            let size = try page().bounds.size
            let settled = try await page().evaluateJavaScript("(({ width, height }) => width === \(Int(size.width)) && height === \(Int(size.height)))(hoshiReader.viewportSize())") as? Bool
            XCTAssertEqual(settled, true, "the page was shown before it had its own size")
            let unfinished = try await page().evaluateJavaScript("!!hoshiTextLayout.unfinished") as? Bool
            XCTAssertEqual(unfinished, false, "too busy to place every sentence break in time")
            let value = try await page().callAsyncJavaScript("""
                const root = document.documentElement, body = document.body, picture = document.querySelector('img')?.getBoundingClientRect();
                const breaks = Array.from(document.querySelectorAll('.hoshi-sentence-page-break, .hoshi-sentence-block-break'));
                const all = Array.from(document.querySelectorAll('body *')), words = Array.from(document.querySelectorAll('.hoshi-word'));
                return JSON.stringify({ window: hoshiReader.viewportSize(), root: [root.scrollWidth, root.scrollHeight], body: [body.scrollWidth, body.scrollHeight],
                    scroll: [body.scrollLeft, body.scrollTop, scrollX, scrollY].map(Math.round), picture: picture && [picture.width, picture.height].map(Math.round),
                    breaks: breaks.map(b => all.indexOf(b)),
                    words: [words.length, words.reduce((lines, word) => lines + word.getClientRects().length, 0)],
                    smaller: Array.from(document.querySelectorAll('.hoshi-word')).filter(word => word.style.fontSize).map(word => Math.round(parseFloat(word.style.fontSize) * 10)) });
                """, arguments: [:], in: nil, contentWorld: .page)
            return try XCTUnwrap(value as? String) + " place \(try await place())"
        }

        private func webView(in view: UIView) -> WKWebView? {
            (view as? WKWebView) ?? view.subviews.lazy.compactMap(webView(in:)).first
        }

        func page() throws -> WKWebView { try XCTUnwrap(webView(in: host.view)) }

        func scrollCoordinator() throws -> ScrollReaderWebView.Coordinator {
            try XCTUnwrap(try page().navigationDelegate as? ScrollReaderWebView.Coordinator)
        }

        func pageCoordinator() throws -> ReaderWebView.Coordinator {
            try XCTUnwrap(try page().navigationDelegate as? ReaderWebView.Coordinator)
        }

        /// How many characters of the chapter come before the text drawn at the page's leading
        /// edge, found by hit-testing the page and not through the reader's own progress.
        func place() async throws -> Int {
            let value = try await page().callAsyncJavaScript("""
                const vertical = getComputedStyle(document.body).writingMode === 'vertical-rl';
                const { width, height } = hoshiReader.viewportSize();
                const at = vertical ? document.caretRangeFromPoint(width - 24, height / 2) : document.caretRangeFromPoint(width / 2, 24);
                if (!at) return -1;
                const before = document.createRange();
                before.setStart(document.body, 0);
                before.setEnd(at.startContainer, at.startOffset);
                return before.toString().length;
                """, arguments: [:], in: nil, contentWorld: .page)
            return try XCTUnwrap(value as? Int)
        }

        /// Goes to a place in the open chapter as the Go to Page sheet does.
        func jump(toProgress progress: Double) async throws {
            model.bridge.send(.restoreProgress(progress))
            model.bridge.updateProgress(progress)
            model.currentProgress = progress
            try await settle("the page to go there") { try await self.place() < 200 }
            try await Task.sleep(for: .milliseconds(150))
        }

        /// Switches the open book between pages and scrolling, as the Appearance sheet does.
        func setContinuous(_ value: Bool) async throws {
            config.continuousMode = value
            try await settle("the other kind of page") {
                self.host.view.layoutIfNeeded()
                return (try? self.page().navigationDelegate is ScrollReaderWebView.Coordinator) == value
            }
            try await shown()
            try await Task.sleep(for: .milliseconds(200))
        }

        /// Turns the page as a swipe does and waits for the new place to be saved.
        func turnPage() async throws {
            let coordinator = try pageCoordinator()
            let gesture = UISwipeGestureRecognizer(), before = try await place()
            let saved = model.currentProgress
            if coordinator.parent.userConfig.verticalWriting { coordinator.handleSwipeRight(gesture) } else { coordinator.handleSwipeLeft(gesture) }
            try await settle("the page to turn") { try await self.place() != before }
            let deadline = Date().addingTimeInterval(1)
            while model.currentProgress == saved, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        }

        /// Scrolls a continuous page this many views on from its start and lifts the finger.
        func scroll(views: Double) async throws {
            let coordinator = try scrollCoordinator(), scroll = try page().scrollView
            let vertical = coordinator.parent.userConfig.verticalWriting, before = model.currentProgress
            // The native size follows the page's, and the page's offset follows the native one.
            try await settle("the native size") {
                let size = try await self.page().evaluateJavaScript(vertical ? "document.documentElement.scrollWidth" : "document.documentElement.scrollHeight")
                return abs((size as? Double ?? 0) - (vertical ? scroll.contentSize.width : scroll.contentSize.height)) < 1
            }
            try await settle("the page to scroll") {
                scroll.contentOffset = vertical
                    ? CGPoint(x: scroll.contentSize.width - scroll.bounds.width * (1 + views), y: scroll.contentOffset.y)
                    : CGPoint(x: scroll.contentOffset.x, y: scroll.bounds.height * views)
                let moved = try await self.page().evaluateJavaScript(vertical ? "-scrollX / hoshiReader.viewportSize().width" : "scrollY / hoshiReader.viewportSize().height")
                return abs((moved as? Double ?? 0) - views) < 0.05
            }
            coordinator.scrollViewDidEndDecelerating(scroll)
            try await settle("the place to be saved") { self.model.currentProgress != before }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    @MainActor func testPagedEPUBArrowsFollowWritingDirectionAndSaveThePage() async throws {
        let text = String(repeating: "<p>青い空に黄色と緑色の花火が開きます。</p>", count: 90)
        for vertical in [true, false] {
            let reader = try await OpenBook(chapters: [text], continuous: false, vertical: vertical, size: CGSize(width: 400, height: 640))
            defer { reader.close() }
            let before = try await reader.place()
            let next = try await reader.pageArrow(vertical ? UIKeyCommand.inputLeftArrow : UIKeyCommand.inputRightArrow)
            XCTAssertFalse(next.allowsAutomaticMirroring)
            XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(next.action), to: nil, from: next, for: nil))
            try await reader.settle("the arrow to advance and save the page") {
                try await reader.place() > before && reader.model.currentProgress > 0
            }
            let previous = try await reader.pageArrow(vertical ? UIKeyCommand.inputRightArrow : UIKeyCommand.inputLeftArrow)
            XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(previous.action), to: nil, from: previous, for: nil))
            try await reader.settle("the opposite arrow to return to the beginning") {
                try await reader.place() == before && reader.model.currentProgress == 0
            }
            try await reader.setContinuous(true)
            let scrolling = try reader.page()
            XCTAssertFalse(scrolling.keyCommands?.contains { $0.action == next.action } == true)
        }
    }

    @MainActor func testPagedEPUBArrowsCrossChaptersAndStayInTheResponderChain() async throws {
        let chapters = ["<p>青い空。</p>", "<p>夏の海。</p>", "<p>白い砂。</p>"]
        let reader = try await OpenBook(chapters: chapters, continuous: false, vertical: false, size: CGSize(width: 400, height: 640))
        defer { reader.close() }
        for target in [1, 2, 1, 0] {
            let arrow = target > reader.model.index ? UIKeyCommand.inputRightArrow : UIKeyCommand.inputLeftArrow
            let command = try await reader.pageArrow(arrow)
            XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(command.action), to: nil, from: command, for: nil))
            try await reader.settle("the next chapter to load") { reader.model.index == target }
            try await reader.shown()
        }
    }

    @MainActor func testPagedEPUBArrowsLeaveEditingAndPresentedContentAlone() async throws {
        let text = "<input type=\"text\" />" + String(repeating: "<p>日本語の本を読みます。</p>", count: 90)
        let reader = try await OpenBook(chapters: [text], continuous: false, vertical: true, size: CGSize(width: 400, height: 640))
        defer { reader.close() }
        let next = try await reader.pageArrow(UIKeyCommand.inputLeftArrow)
        let page = try XCTUnwrap(try reader.page() as? HoshiWKWebView)
        @MainActor func active() -> Bool { page.keyCommands?.contains { $0.action == next.action } == true }
        // UIKit can still dispatch an action from a command it cached before the focus changed.
        _ = try await page.evaluateJavaScript("getSelection().selectAllChildren(document.querySelector('p'))")
        try await reader.settle("arrows to stay with the text selection") { page.hasSelection && !active() }
        _ = UIApplication.shared.sendAction(try XCTUnwrap(next.action), to: page, from: next, for: nil)
        _ = try await page.evaluateJavaScript("getSelection().removeAllRanges()")
        try await reader.settle("the selection to clear") { active() }
        _ = try await page.evaluateJavaScript("document.querySelector('input').focus({preventScroll: true})")
        try await reader.settle("arrows to stay with the input") { !active() }
        _ = UIApplication.shared.sendAction(try XCTUnwrap(next.action), to: page, from: next, for: nil)
        _ = try await page.evaluateJavaScript("document.activeElement.blur()")
        try await reader.settle("the reader to accept arrows again") { active() }
        reader.model.activeSheet = .chapters
        try await reader.settle("the chapter picker to take the keyboard") {
            guard let sheet = page.window?.rootViewController?.presentedViewController else { return false }
            return !sheet.isBeingPresented && !active()
        }
        _ = UIApplication.shared.sendAction(try XCTUnwrap(next.action), to: page, from: next, for: nil)
        reader.model.activeSheet = nil
        try await reader.settle("the chapter picker to close") {
            page.window?.rootViewController?.presentedViewController == nil && active()
        }
        XCTAssertEqual(reader.model.currentProgress, 0)
        let top = try await page.evaluateJavaScript("document.body.scrollTop") as? Int
        XCTAssertEqual(top, 0)
        XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(next.action), to: nil, from: next, for: nil))
        try await reader.settle("the keyboard to work after the sheet closes") { reader.model.currentProgress > 0 }
    }

    @MainActor func testScrollingReusesChapterCountsUntilTheTextChanges() async throws {
        let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: true, vertical: false,
                                        size: CGSize(width: 400, height: 640))
        defer { reader.close() }
        try await reader.scroll(views: 2)
        let result = try await reader.page().callAsyncJavaScript("""
            const reader = window.hoshiReader;
            const count = reader.countChars;
            let calls = 0;
            reader.countChars = function(text) { calls++; return count.call(this, text); };
            const original = reader.calculateProgress();
            calls = 0;
            for (let i = 0; i < 10; i++) reader.calculateProgress();
            const repeated = calls;
            const paragraph = document.createElement("p");
            paragraph.textContent = "海岸".repeat(1000);
            document.body.append(paragraph);
            await Promise.resolve();
            const edited = reader.calculateProgress();
            reader.buildNodeOffsets();
            return [original, repeated, edited, reader.calculateProgress()];
            """, arguments: [:], in: nil, contentWorld: .page) as? [Double]
        let values = try XCTUnwrap(result)
        XCTAssertGreaterThan(values[0], 0)
        XCTAssertEqual(values[1], 0, "A stationary chapter should not be normalized on each scroll event")
        XCTAssertLessThan(values[2], values[0])
        XCTAssertEqual(values[2], values[3], accuracy: 0.0001)
    }

    @MainActor func testScrollSamplesCoalesceAndRecoverAfterWebKitError() async throws {
        let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: true, vertical: false,
                                        size: CGSize(width: 400, height: 640))
        defer { reader.close() }
        let page = try reader.page(), coordinator = try reader.scrollCoordinator()
        page.scrollView.delegate = nil
        _ = try await page.evaluateJavaScript("""
            window.samples = 0;
            hoshiReader.calculateProgress = () => {
                if (++window.samples === 1) throw new Error("measurement interrupted");
                return 0.4;
            };
            0
            """)
        coordinator.scrollViewDidScroll(page.scrollView)
        for _ in 0..<30 { coordinator.saveBookmark() }
        try await reader.settle("the new bookmark after an error") {
            BookStorage.loadBookmark(root: reader.root)?.progress == 0.4
        }
        try await Task.sleep(for: .milliseconds(400))
        let total = try await page.evaluateJavaScript("window.samples") as? Int
        XCTAssertLessThanOrEqual(try XCTUnwrap(total), 3, "One running, one queued and one settled measurement")
        XCTAssertEqual(reader.model.currentProgress, 0.4, accuracy: 0.0001)
    }

    /// Scrolling keeps the reading place inside a paragraph taller than the page when the reader
    /// is folded, unfolded, rotated or opened again. The page used to return to the paragraph's
    /// first line. A paragraph without kanji is a single text node; one with kanji is many, whose
    /// kana still belong to the paragraph itself.
    @MainActor func testContinuousReaderKeepsItsPlaceInsideALongParagraph() async throws {
        let sentences = [("kana", "ねこがほんをよんでいるあいだにあめがふりはじめてにわのきがゆっくりとゆれていました。"),
                         ("kanji", "猫が本を読んでいるあいだに雨が降り始めて庭の木がゆっくりと揺れていました。")]
        let folded = CGSize(width: 400, height: 640), unfolded = CGSize(width: 640, height: 420)
        for vertical in [false, true] {
            for (kind, sentence) in sentences {
                let name = "\(vertical ? "vertical" : "horizontal") \(kind)"
                let paragraph = "<p>" + (1...60).map { "\($0)。" + sentence }.joined() + "</p>"
                let reader = try await OpenBook(chapters: [String(repeating: paragraph, count: 3)], continuous: true, vertical: vertical, size: folded)
                var open = reader
                defer { open.close() }
                try await reader.scroll(views: 2)
                let before = try await reader.place()
                XCTAssertGreaterThan(before, 400, "\(name): the place must be far inside the first paragraph")
                XCTAssertLessThan(before, 2_200, "\(name): the place must be far inside the first paragraph")
                try await reader.resize(unfolded)
                let wide = try await reader.place()
                // Lines wrap elsewhere at the new size, so the first one can differ by a line.
                XCTAssertEqual(Double(wide), Double(before), accuracy: 60, "\(name): after unfolding")
                try await reader.resize(folded)
                let back = try await reader.place()
                XCTAssertEqual(Double(back), Double(before), accuracy: 60, "\(name): after folding again")
                reader.close(deletingBook: false)
                open = try await OpenBook(reopening: reader.root, continuous: true, vertical: vertical, size: folded)
                let reopened = try await open.place()
                XCTAssertEqual(Double(reopened), Double(before), accuracy: 60, "\(name): after opening the book again")
            }
        }
    }

    /// The line the reader returns to keeps the furigana drawn above it, or beside it in vertical
    /// writing, and is found while WebKit still reports the page's width as its default 980 points.
    @MainActor func testContinuousReaderReturnsToAWholeLineWithItsFurigana() async throws {
        let sentence = "<ruby>猫<rt>ねこ</rt></ruby>がほんをよんでいるあいだに<ruby>雨<rt>あめ</rt></ruby>がふりはじめてにわの<ruby>木<rt>き</rt></ruby>がゆっくりとゆれていました。"
        let paragraph = "<p>" + (1...60).map { "\($0)。" + sentence }.joined() + "</p>"
        for vertical in [false, true] {
            let name = vertical ? "vertical" : "horizontal"
            let reader = try await OpenBook(chapters: [String(repeating: paragraph, count: 3)], continuous: true, vertical: vertical, size: CGSize(width: 400, height: 640))
            defer { reader.close() }
            try await reader.scroll(views: 2)
            let before = try await reader.place()
            for size in [CGSize(width: 640, height: 420), CGSize(width: 400, height: 640)] {
                try await reader.resize(size)
                let cut = try await reader.page().callAsyncJavaScript("""
                    const { width } = hoshiReader.viewportSize();
                    return Array.from(document.querySelectorAll('rt')).filter(rt => {
                        const box = rt.getClientRects()[0], base = rt.parentElement.getClientRects()[0];
                        return vertical ? base.right <= width && base.right > width - 20 && box.right > width + 1
                                        : base.top >= 0 && base.top < 20 && box.top < -1;
                    }).length;
                    """, arguments: ["vertical": vertical], in: nil, contentWorld: .page)
                XCTAssertEqual(cut as? Int, 0, "\(name): the top line's furigana is cut off at \(size)")
            }
            // WebKit can report another width for some frames while a page opens or is resized.
            let measured = try await reader.page().callAsyncJavaScript("""
                const width = innerWidth, before = hoshiReader.calculateProgress();
                Object.defineProperty(window, 'innerWidth', { value: 980, configurable: true, writable: true });
                await window.hoshiReader.restoreProgress(progress);
                const during = hoshiReader.calculateProgress();
                window.innerWidth = width;
                return [before, during];
                """, arguments: ["progress": reader.model.currentProgress], in: nil, contentWorld: .page) as? [Double]
            XCTAssertEqual(measured?.first, measured?.last, "\(name): the place measured with the width still unsettled")
            let after = try await reader.place()
            XCTAssertEqual(Double(after), Double(before), accuracy: 60, "\(name): with the width still unsettled")
        }
    }

    /// A chapter over 120,000 characters keeps its paragraphs whole, so one can run on for pages.
    /// Such a paragraph used to count as read from its second page on: a fold, a rotation or a
    /// reopen then skipped the rest of it. Past 99% of a chapter it went on to the last page.
    @MainActor func testPagedReaderKeepsItsPageInAVeryLongChapter() async throws {
        let sentence = "ねこがほんをよんでいるあいだにあめがふりはじめてにわのきがゆっくりとゆれていました。"
        let text = (1...60).map { "\($0)。" + sentence }.joined(), paragraph = "<p>" + text + "</p>"
        let folded = CGSize(width: 400, height: 640), unfolded = CGSize(width: 640, height: 420)
        for vertical in [false, true] {
            let reader = try await OpenBook(chapters: [String(repeating: paragraph, count: 52)], continuous: false, vertical: vertical, size: folded)
            defer { reader.close() }
            let total = reader.model.bookInfo.characterCount
            XCTAssertGreaterThan(total, 120_000, "the chapter must be long enough to stay in one piece")
            // The saved count leaves out punctuation, which place() includes.
            let scale = Double(text.count * 52) / Double(total)
            for (where_, start) in [("in the middle", total / 2), ("close to the end", total - 1_000)] {
                let name = "\(vertical ? "vertical" : "horizontal") \(where_)"
                reader.model.jumpToCharacter(start)
                try await reader.settle("the jump") { abs(Double(try await reader.place()) - Double(start) * scale) < 2_600 }
                try await Task.sleep(for: .milliseconds(200))
                let landed = try await reader.place()
                XCTAssertEqual(Double(landed), Double(start) * scale, accuracy: 500, "\(name): the jump opened another page")
                try await reader.turnPage()
                let first = try await reader.place()
                try await reader.turnPage()
                let before = try await reader.place(), length = before - first
                XCTAssertGreaterThan(length, 100, "\(name): a page holds more text than that")
                XCTAssertLessThan(length, 500, "\(name): one swipe must turn one page")
                // At another size the page holding the same text begins up to a page earlier.
                try await reader.resize(unfolded)
                let wide = try await reader.place()
                XCTAssertLessThanOrEqual(wide, before + 30, "\(name): unfolding skipped ahead")
                XCTAssertGreaterThan(wide, before - 500, "\(name): unfolding went back")
                try await reader.resize(folded)
                let back = try await reader.place()
                XCTAssertEqual(Double(back), Double(before), accuracy: 30, "\(name): after folding again")
            }
        }
    }

    /// The page is measured in its own process, so a chapter can turn before the answer arrives.
    /// The old chapter's progress must not become the place in the new one.
    @MainActor func testProgressMeasuredBeforeAChapterTurnIsNotSavedInTheNextChapter() async throws {
        let paragraph = "<p>" + String(repeating: "ねこがほんをよんでいるあいだにあめがふりはじめてにわのきがゆっくりとゆれていました。", count: 80) + "</p>"
        for continuous in [true, false] {
            let name = continuous ? "scrolling" : "paged"
            let reader = try await OpenBook(chapters: [paragraph, paragraph], continuous: continuous, vertical: false, size: CGSize(width: 400, height: 640))
            defer { reader.close() }
            if continuous {
                try await reader.scroll(views: 3)
                let coordinator = try reader.scrollCoordinator(), scroll = try reader.page().scrollView
                coordinator.scrollViewDidScroll(scroll)
                coordinator.saveBookmark()
                // The finger lifts well past the end of the chapter.
                scroll.contentOffset.y = scroll.contentSize.height - scroll.bounds.height + 200
                var target = scroll.contentOffset
                coordinator.scrollViewWillEndDragging(scroll, withVelocity: .zero, targetContentOffset: &target)
            } else {
                try await reader.turnPage()
                try reader.pageCoordinator().saveBookmark()
                XCTAssertTrue(reader.model.nextChapter())
            }
            XCTAssertEqual(reader.model.index, 1, name)
            try await reader.shown()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(reader.model.currentProgress, 0, "\(name): the new chapter opens at its start")
            let bookmark = try XCTUnwrap(BookStorage.loadBookmark(root: reader.root))
            XCTAssertEqual(bookmark.chapterIndex, 1, name)
            XCTAssertEqual(bookmark.progress, 0, "\(name): the saved place is the start of the new chapter")
        }
    }

    /// The audiobook moves the page as well. When the chapter turns before that page is measured,
    /// the old chapter's progress must not become the place in the new one.
    @MainActor func testAudiobookProgressMeasuredBeforeAChapterTurnIsNotSavedInTheNextChapter() async throws {
        let paragraph = "<p>" + String(repeating: "ねこがほんをよんでいるあいだにあめがふりはじめてにわのきがゆっくりとゆれていました。", count: 80) + "</p>"
        for continuous in [true, false] {
            let name = continuous ? "scrolling" : "paged"
            let reader = try await OpenBook(chapters: [paragraph, paragraph], continuous: continuous, vertical: false, size: CGSize(width: 400, height: 640))
            defer { reader.close() }
            try await Task.sleep(for: .milliseconds(300))
            var applied = false
            reader.model.bridge.send(.applySasayakiCues(#"[{"id":"cue","start":2800,"length":12}]"#) { applied = true })
            try await reader.settle("the cues") { applied }
            // The next sentence is read out as the reader turns the chapter.
            reader.model.bridge.send(.highlightSasayakiCue(id: "cue", reveal: true))
            XCTAssertTrue(reader.model.nextChapter())
            try await reader.shown()
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(reader.model.index, 1, name)
            XCTAssertEqual(reader.model.currentProgress, 0, "\(name): the new chapter opens at its start")
            let bookmark = try XCTUnwrap(BookStorage.loadBookmark(root: reader.root))
            XCTAssertEqual(bookmark.chapterIndex, 1, name)
            XCTAssertEqual(bookmark.progress, 0, "\(name): the saved place is the start of the new chapter")
        }
    }

    /// Opening a scrolling book, moving the page a little and back, and closing it again must keep
    /// the place, however often. The line above overlaps the top line's furigana, so it is measured
    /// as still in view and the place goes back one line every time.
    @MainActor func testContinuousReaderKeepsItsPlaceOverManyReopens() async throws {
        let sentence = "<ruby>猫<rt>ねこ</rt></ruby>がほんをよんでいるあいだに<ruby>雨<rt>あめ</rt></ruby>がふりはじめてにわの<ruby>木<rt>き</rt></ruby>がゆっくりとゆれていました。"
        let paragraph = "<p>" + (1...60).map { "\($0)。" + sentence }.joined() + "</p>"
        let size = CGSize(width: 400, height: 640)
        for vertical in [false, true] {
            let name = vertical ? "vertical" : "horizontal"
            var open = try await OpenBook(chapters: [String(repeating: paragraph, count: 3)], continuous: true, vertical: vertical, size: size)
            defer { open.close() }
            try await open.scroll(views: 2)
            var counts = [open.model.currentCharacter]
            for _ in 0..<6 {
                open.close(deletingBook: false)
                open = try await OpenBook(reopening: open.root, continuous: true, vertical: vertical, size: size)
                try await Task.sleep(for: .milliseconds(300))
                // A finger that moves the page and brings it back to where it was.
                let coordinator = try open.scrollCoordinator(), scroll = try open.page().scrollView
                coordinator.scrollViewDidScroll(scroll)
                coordinator.scrollViewDidEndDragging(scroll, willDecelerate: false)
                try await Task.sleep(for: .milliseconds(300))
                counts.append(open.model.currentCharacter)
            }
            // The first reopening can settle on a whole line.
            XCTAssertEqual(Double(counts[6]), Double(counts[1]), accuracy: 5, "\(name): \(counts)")
        }
    }

    /// Pages begin at other places than a scrolled view, so a switch can show up to a page of what
    /// came before. Switching to and fro without reading must not add up, nor move the saved place.
    @MainActor func testSwitchingBetweenPagesAndScrollingDoesNotMoveThePlace() async throws {
        for vertical in [false, true] {
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: false, vertical: vertical, size: CGSize(width: 400, height: 640))
            defer { reader.close() }
            for _ in 0..<4 { try await reader.turnPage() }
            let saved = reader.model.currentProgress, paged = try await reader.place()
            XCTAssertGreaterThan(saved, 0.05)
            var pagedPlaces: [Int] = [], scrolled: [Int] = []
            for _ in 0..<3 {
                try await reader.setContinuous(true)
                scrolled.append(try await reader.place())
                XCTAssertEqual(reader.model.currentProgress, saved, "scrolling saved a place nobody went to")
                try await reader.setContinuous(false)
                pagedPlaces.append(try await reader.place())
                XCTAssertEqual(reader.model.currentProgress, saved, "the pages saved a place nobody went to")
            }
            print("switching \(vertical ? "vertical" : "horizontal"): page \(paged), then pages \(pagedPlaces), scrolled \(scrolled)")
            XCTAssertEqual(pagedPlaces, Array(repeating: paged, count: 3), "\(vertical ? "vertical" : "horizontal")")
            XCTAssertEqual(Set(scrolled).count, 1, "\(vertical ? "vertical" : "horizontal"): \(scrolled)")
        }
    }

    /// A chapter as books have them: kanji with furigana, kana and a picture. It is short enough
    /// for its sentence breaks to be placed well within the time the layout allows itself.
    private static let ordinaryChapter: String = {
        let sentence = "<ruby>私<rt>わたし</rt></ruby>は毎日<ruby>日本語<rt>にほんご</rt></ruby>の本を少しずつ読みます。次の文章もみんなで一緒に楽しく読みましょう。"
        let picture = "<p><img src=\"data:image/svg+xml;base64,"
            + Data("<svg xmlns='http://www.w3.org/2000/svg' width='600' height='900'><rect width='600' height='900' fill='gray'/></svg>".utf8).base64EncodedString() + "\"/></p>"
        // Too long for a line of the folded page, so it is drawn smaller there.
        let longReading = "<p>これは<ruby>長<rt>\(String(repeating: "ア", count: 54))</rt></ruby>です。</p>"
        return (1...24).map { "<p>\($0)、" + String(repeating: sentence, count: 6) + "</p>" + ($0 == 14 ? picture : $0 == 20 ? longReading : "") }.joined()
    }()

    /// A fold, a rotation or a Split View divider lays the open page out again. It used to load the
    /// chapter in a new web view, twice, and took a second or more. The page must then look exactly
    /// like the same book opened at that size.
    @MainActor func testAFoldLaysTheOpenPageOutAgainInsteadOfLoadingIt() async throws {
        let folded = CGSize(width: 390, height: 760), unfolded = CGSize(width: 900, height: 640)
        for (continuous, vertical) in [(false, true), (false, false), (true, true), (true, false)] {
            let name = "\(continuous ? "scrolling" : "paged") \(vertical ? "vertical" : "horizontal")"
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: continuous, vertical: vertical, size: folded)
            var closed = false
            defer { if !closed { reader.close() } }
            if continuous { try await reader.scroll(views: 6) } else { for _ in 0..<6 { try await reader.turnPage() } }
            let page = try reader.page(), saved = reader.model.currentProgress, place = try await reader.place()
            _ = try await page.evaluateJavaScript("window.openedBeforeTheFold = true")

            var times: [Int] = [], places = [place]
            for size in [unfolded, folded, unfolded, folded, unfolded] {
                let started = ProcessInfo.processInfo.systemUptime
                try await reader.resize(size)
                times.append(Int((ProcessInfo.processInfo.systemUptime - started) * 1000))
                XCTAssertTrue(try reader.page() === page, "\(name): the page was replaced")
                let same = try await reader.page().evaluateJavaScript("window.openedBeforeTheFold === true") as? Bool
                XCTAssertEqual(same, true, "\(name): the chapter was loaded again")
                XCTAssertEqual(reader.model.currentProgress, saved, "\(name): a fold is not reading")
                if size == folded {
                    places.append(try await reader.place())
                }
            }
            // A finger can leave a scrolling page between two lines; the first fold aligns it to one.
            XCTAssertEqual(Double(places[1]), Double(place), accuracy: continuous ? 45 : 0, "\(name): folding back must show the page it started from")
            XCTAssertEqual(places[2], places[1], "\(name): the place moved with every fold")
            print("a fold takes \(times) ms, \(name)")
            let refitted = try await reader.appearance()
            if !continuous {
                // What scrolls the page without the reader, such as VoiceOver, may stop at any page
                // of the new size and nowhere else.
                let snapped = try await reader.page().callAsyncJavaScript("""
                    const context = hoshiReader.getScrollContext(), stops = [];
                    for (const page of [2, 2.3, 1]) {
                        hoshiReader.setScrollOffset(context, page * context.pageSize);
                        for (let frame = 0; frame < 6; frame++) await new Promise(resolve => requestAnimationFrame(resolve));
                        stops.push(hoshiReader.getPagePosition(context) / context.pageSize);
                    }
                    return stops;
                    """, arguments: [:], in: nil, contentWorld: .page) as? [Double]
                XCTAssertEqual(snapped, [2, 2, 1], name)
            }
            reader.close(deletingBook: false); closed = true

            let opened = try await OpenBook(reopening: reader.root, continuous: continuous, vertical: vertical, size: unfolded)
            defer { opened.close() }
            let fresh = try await opened.appearance()
            XCTAssertEqual(refitted, fresh, "\(name): unlike the same book opened at this size")
            if !continuous {
                try await opened.turnPage()
                XCTAssertNotEqual(opened.model.currentProgress, saved, name)
            }
        }
    }

    /// A poem whose style sheet gives every line a block of its own on a wide page. The word 朝日
    /// stands across the end of a line, so it is one word only while the lines run on.
    private static let poem: String = {
        let line = "<span class=\"line\">日が山の上に昇る静かな春の朝</span>"
        return "<style>@media (min-width: 600px) { .line { display: block; } }</style>"
            + (1...30).map { "<p>\($0)、" + String(repeating: line, count: 9) + "と、猫が言った。</p>" }.joined()
    }()

    /// A book's own style sheet can lay out its text in other blocks for a wide page. Its words and
    /// sentences, and with them the lines and page breaks, then end elsewhere.
    @MainActor func testAFoldFollowsABookThatLaysItsTextOutDifferentlyOnAWidePage() async throws {
        let folded = CGSize(width: 390, height: 760), unfolded = CGSize(width: 900, height: 640)
        for (continuous, vertical) in [(false, true), (false, false), (true, true), (true, false)] {
            let name = "\(continuous ? "scrolling" : "paged") \(vertical ? "vertical" : "horizontal")"
            let reader = try await OpenBook(chapters: [Self.poem], continuous: continuous, vertical: vertical, size: folded)
            var closed = false
            defer { if !closed { reader.close() } }
            if continuous { try await reader.scroll(views: 4) } else { for _ in 0..<4 { try await reader.turnPage() } }
            let saved = reader.model.currentProgress
            try await reader.resize(unfolded)
            let wide = try await reader.appearance()
            try await reader.resize(folded)
            let narrow = try await reader.appearance()
            let preserved = try await reader.page().evaluateJavaScript("hoshiTextLayout.textPreserved") as? Bool
            XCTAssertEqual(preserved, true, "\(name): the text itself must not change")
            XCTAssertEqual(reader.model.currentProgress, saved, "\(name): a fold is not reading")
            reader.close(deletingBook: false); closed = true

            var words: [String] = []
            for (size, refitted) in [(unfolded, wide), (folded, narrow)] {
                let opened = try await OpenBook(reopening: reader.root, continuous: continuous, vertical: vertical, size: size)
                let fresh = try await opened.appearance()
                words.append(try XCTUnwrap(fresh.firstMatch(of: /"words":\[[^\]]*\]/).map { String($0.output) }, fresh))
                opened.close(deletingBook: false)
                XCTAssertEqual(refitted, fresh, "\(name), \(Int(size.width)) wide: unlike the same book opened at this size")
            }
            XCTAssertNotEqual(words[0], words[1], "\(name): the poem's words end elsewhere on a wide page, or this proves nothing")
            try? FileManager.default.removeItem(at: reader.root)
        }
    }

    /// Holding words together puts elements into boxes, and a rule for direct or first children
    /// then no longer fits them. That is no other layout for another width.
    @MainActor func testABookWithRulesForDirectChildrenIsNotOpenedAgainByAFold() async throws {
        let chapter = "<style>h1 { display: flex; } p > ruby { display: inline-flex; } p > span:first-child { display: inline-block; } br:first-child { display: none; }</style>"
            + "<h1><ruby>春<rt>はる</rt></ruby>の本</h1>"
            + (1...20).map { "<p><br/><span>\($0)、朝</span>日が昇る。<ruby>私<rt>わたし</rt></ruby>は毎日本を読みます。</p>" }.joined()
        for continuous in [false, true] {
            let reader = try await OpenBook(chapters: [chapter], continuous: continuous, vertical: false, size: CGSize(width: 390, height: 760))
            defer { reader.close() }
            _ = try await reader.page().evaluateJavaScript("window.openedBeforeTheFold = true")
            for size in [CGSize(width: 900, height: 640), CGSize(width: 390, height: 760)] {
                try await reader.resize(size)
                let same = try await reader.page().evaluateJavaScript("window.openedBeforeTheFold === true") as? Bool
                XCTAssertEqual(same, true, "\(continuous ? "scrolling" : "paged"), \(Int(size.width)) wide: the chapter was loaded again")
            }
        }
    }

    /// A chapter opened again for its new size has its translation buttons in their sentences.
    @MainActor func testTranslationButtonsAreBackWhenAFoldOpensTheChapterAgain() async throws {
        let folded = CGSize(width: 390, height: 760), unfolded = CGSize(width: 900, height: 640)
        let reader = try await OpenBook(chapters: [Self.poem], continuous: false, vertical: false, size: folded)
        defer { reader.close() }
        let anchors = try await reader.page().callAsyncJavaScript("""
            const { chars } = hoshiTranslations.scanChapter(), anchors = [];
            let start = 0;
            chars.forEach((character, index) => {
                if (character !== 'た') return;
                anchors.push({ id: String(index), start, len: index + 1 - start, text: chars.slice(start, index + 1).join('') });
                start = index + 1;
            });
            return JSON.stringify(anchors);
            """, arguments: [:], in: nil, contentWorld: .page) as? String
        let bridge = reader.model.bridge
        bridge.updateState(url: try XCTUnwrap(bridge.chapterURL), progress: reader.model.currentProgress, sentenceAnchors: try XCTUnwrap(anchors))
        try await reader.resize(unfolded)
        let buttons = try await reader.page().callAsyncJavaScript("""
            return Array.from(document.querySelectorAll('.hoshi-tl')).filter(button => button.closest('p').textContent.trim().startsWith(
                String(Array.from(document.querySelectorAll('.hoshi-tl')).indexOf(button) + 1) + '、')).length;
            """, arguments: [:], in: nil, contentWorld: .page) as? Int
        XCTAssertEqual(buttons, 30)
    }

    /// The page stays hidden until it stands at its place, so nothing that goes wrong while the
    /// text is fitted may keep it from getting there.
    @MainActor func testAPageIsShownAfterAFoldThatCouldNotFitItsText() async throws {
        for continuous in [false, true] {
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: continuous, vertical: false, size: CGSize(width: 390, height: 760))
            defer { reader.close() }
            _ = try await reader.page().evaluateJavaScript("hoshiTextLayout.resize = () => { throw new Error('fixture'); }; 0")
            try await reader.resize(CGSize(width: 900, height: 640))
            XCTAssertEqual(try reader.page().alpha, 1, continuous ? "scrolling" : "paged")
        }
    }

    /// When a page of vertical text gets wider, WebKit can leave its document scrolled sideways by
    /// the difference for some frames. Every line was then measured that far off its place, and the
    /// chapter's sentences were divided over its pages in another way.
    @MainActor func testSentenceBreaksDoNotDependOnWhereTheDocumentIs() async throws {
        let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: false, vertical: true, size: CGSize(width: 900, height: 620))
        defer { reader.close() }
        let value = try await reader.page().callAsyncJavaScript("""
            const breaks = () => Array.from(document.body.querySelectorAll('*'))
                .map((element, index) => /hoshi-sentence-(page|block)-break/.test(element.className) ? index : -1).filter(index => index >= 0);
            const results = [];
            for (const offset of [0, -434, 57]) {
                document.documentElement.style.transform = `translateX(${offset}px)`;
                hoshiTextLayout.resize(hoshiReader);
                results.push(breaks());
            }
            document.documentElement.style.transform = '';
            return results;
            """, arguments: [:], in: nil, contentWorld: .page)
        let breaks = try XCTUnwrap(value as? [[Int]])
        XCTAssertFalse(breaks[0].isEmpty)
        XCTAssertEqual(breaks[1], breaks[0])
        XCTAssertEqual(breaks[2], breaks[0])
    }

    /// A fold changes the reader's size more than once: first the window, then its safe areas. Only
    /// the last size counts, however far the page got with the ones before it.
    @MainActor func testSizesInQuickSuccessionEndAtTheLastOne() async throws {
        for (continuous, vertical) in [(false, true), (false, false), (true, true), (true, false)] {
            let name = "\(continuous ? "scrolling" : "paged") \(vertical ? "vertical" : "horizontal")"
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: continuous, vertical: vertical, size: CGSize(width: 390, height: 760))
            var closed = false
            defer { if !closed { reader.close() } }
            if continuous { try await reader.scroll(views: 6) } else { for _ in 0..<6 { try await reader.turnPage() } }
            let saved = reader.model.currentProgress
            for wait in [0, 8, 20, 45, 90, 150] {
                reader.setSize(CGSize(width: 700, height: 700))
                try await Task.sleep(for: .milliseconds(wait))
                try await reader.resize(CGSize(width: 900, height: 640))
                reader.setSize(CGSize(width: 390, height: 760))
                try await Task.sleep(for: .milliseconds(wait))
                try await reader.resize(CGSize(width: 900, height: 620))
            }
            XCTAssertEqual(reader.model.currentProgress, saved, name)
            let refitted = try await reader.appearance()
            reader.close(deletingBook: false); closed = true
            let opened = try await OpenBook(reopening: reader.root, continuous: continuous, vertical: vertical, size: CGSize(width: 900, height: 620))
            defer { opened.close() }
            let fresh = try await opened.appearance()
            XCTAssertEqual(refitted, fresh, name)
        }
    }

    /// A swipe can still wait for its answer when the page is folded. The place that is saved and
    /// the page that is shown must stay the same one.
    @MainActor func testASwipeDuringAFoldLeavesTheSavedPageOnScreen() async throws {
        let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: false, vertical: false, size: CGSize(width: 390, height: 760))
        var closed = false
        defer { if !closed { reader.close() } }
        for _ in 0..<4 { try await reader.turnPage() }
        let sizes = [CGSize(width: 900, height: 640), CGSize(width: 390, height: 760)]
        for turn in 0..<4 {
            let page = try reader.page(), layout = try reader.layout(), place = reader.model.currentProgress
            try reader.pageCoordinator().handleSwipeLeft(UISwipeGestureRecognizer())
            if turn < 2 {
                // Before the page has answered the swipe.
                try reader.foldNow(sizes[turn])
            } else {
                // After that answer and before the one about the place to save.
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                    page.evaluateJavaScript("0") { _, _ in done.resume(with: Result { try reader.foldNow(sizes[turn - 2]) }) }
                }
            }
            XCTAssertEqual(try reader.layout(), layout + 1, "the fold did not come during the swipe")
            try await Task.sleep(for: .milliseconds(300))
            try await reader.shown()
            XCTAssertEqual(reader.model.currentProgress, place, "swipe \(turn): a page was saved that is not shown")
        }
        let shown = try await reader.appearance()
        reader.close(deletingBook: false); closed = true
        let opened = try await OpenBook(reopening: reader.root, continuous: false, vertical: false, size: sizes[1])
        defer { opened.close() }
        let saved = try await opened.appearance()
        XCTAssertEqual(shown, saved)

        // The scrolling reader measures its place when the finger has left the page.
        let scrolling = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: true, vertical: false, size: sizes[1])
        defer { scrolling.close() }
        try await scrolling.scroll(views: 3)
        let place = scrolling.model.currentProgress, view = try scrolling.page().scrollView
        // Without the measurements on the way there, only the one at the end is left.
        view.delegate = nil
        view.contentOffset.y += 1_500
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(scrolling.model.currentProgress, place)
        try scrolling.scrollCoordinator().scrollViewDidEndDecelerating(view)
        try scrolling.foldNow(sizes[0])
        try await Task.sleep(for: .milliseconds(300))
        try await scrolling.shown()
        let measured = try await scrolling.page().evaluateJavaScript("hoshiReader.calculateProgress()") as? Double
        XCTAssertEqual(try XCTUnwrap(measured), scrolling.model.currentProgress, accuracy: 0.01)
        XCTAssertEqual(scrolling.model.currentProgress, place)
    }

    /// While a page is laid out again it can be sent elsewhere, by a link or by Go to Page. It must
    /// go there and not back to the place it had before. A size that is replaced costs no layout.
    @MainActor func testAJumpWhileThePageIsLaidOutAgainIsNotUndone() async throws {
        let paragraph = "<p>" + String(repeating: "ねこがほんをよんでいるあいだにあめがふりはじめてにわのきがゆっくりとゆれていました。", count: 60) + "</p>"
        for continuous in [true, false] {
            let name = continuous ? "scrolling" : "paged"
            let reader = try await OpenBook(chapters: [paragraph + "<p id=\"target\">ここがもくてきちです。</p>" + paragraph],
                                            continuous: continuous, vertical: false, size: CGSize(width: 400, height: 640))
            defer { reader.close() }
            func run(_ script: String) async throws -> Int {
                let value = try await reader.page().callAsyncJavaScript("""
                    const layOut = () => hoshiReader.resize(hoshiReader.layout + 1, hoshiReader.pageWidth, hoshiReader.pageHeight, { fragment: null, progress: 0.9 });
                    const refit = hoshiTextLayout.resize;
                    let refits = 0;
                    hoshiTextLayout.resize = function (reader) { refits++; refit.call(this, reader); };
                    \(script)
                    for (let frame = 0; frame < 10; frame++) await new Promise(resolve => requestAnimationFrame(resolve));
                    hoshiTextLayout.resize = refit;
                    return refits;
                    """, arguments: [:], in: nil, contentWorld: .page)
                return try XCTUnwrap(value as? Int)
            }
            for jump in ["hoshiReader.jumpToFragment('target')", "hoshiReader.restoreProgress(0.5)"] {
                var refits = try await run("layOut(); \(jump);")
                XCTAssertEqual(refits, 1, name)
                let place = try await reader.place()
                XCTAssertEqual(Double(place), 2_520, accuracy: 400, "\(name): \(jump)")
                refits = try await run("layOut(); layOut(); layOut();")
                XCTAssertEqual(refits, 1, "\(name): laid out for sizes it no longer has")
                let back = try await reader.place()
                XCTAssertGreaterThan(back, 3_800, name)
            }
        }
    }

    /// The audiobook goes on to a sentence of another page just before or while a fold lays the page
    /// out. The sentence's place was saved, but the page then went back to the one it had before.
    @MainActor func testAnAudiobookSentenceReachedDuringAFoldStaysOnScreen() async throws {
        let sizes = [CGSize(width: 390, height: 760), CGSize(width: 900, height: 640)]
        for (continuous, vertical) in [(false, false), (false, true), (true, false), (true, true)] {
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: continuous, vertical: vertical, size: sizes[0])
            defer { reader.close() }
            try await reader.listen(to: [(0, 10), (0, 1_500)])
            for (index, moment) in [-1, 0, 20, 60].enumerated() {
                let name = "\(continuous ? "scrolling" : "paged") \(vertical ? "vertical" : "horizontal"), \(moment) ms after the fold"
                reader.read(sentence: 0)
                try await reader.jump(toProgress: 0)
                if moment < 0 { reader.read(sentence: 1) }
                try reader.foldNow(sizes[(index + 1) % 2])
                if moment > 0 { try await Task.sleep(for: .milliseconds(moment)) }
                if moment >= 0 { reader.read(sentence: 1) }
                try await reader.shown()
                try await reader.settle("the sentence's place to be saved, \(name)") { reader.model.currentProgress > 0 }
                try await Task.sleep(for: .milliseconds(300))
                let value = try await reader.page().callAsyncJavaScript("""
                    const cue = hoshiReader.getRect(hoshiReader.cueTargets.get('sentence1')[0]), { width, height } = hoshiReader.viewportSize();
                    return [hoshiReader.calculateProgress(), cue.right > 0 && cue.left < width && cue.bottom > 0 && cue.top < height ? 1 : 0];
                    """, arguments: [:], in: nil, contentWorld: .page)
                let shown = try XCTUnwrap(value as? [Double])
                XCTAssertEqual(shown[1], 1, "\(name): the sentence is on another page")
                XCTAssertEqual(shown[0], reader.model.currentProgress, accuracy: 0.002, "\(name): another place was saved than the one shown")
            }
            // Where the reader goes meanwhile matters more than the sentence.
            reader.read(sentence: 0)
            try await reader.jump(toProgress: 0)
            try reader.foldNow(sizes[1])
            reader.read(sentence: 1)
            reader.model.jumpToCharacter(4_200)
            reader.deliver()
            try await Task.sleep(for: .milliseconds(700))
            try await reader.shown()
            XCTAssertEqual(reader.model.currentProgress, 4_200 / 6_037, accuracy: 0.05, "\(continuous) \(vertical): the sentence took the reader away")
            let place = try await reader.page().evaluateJavaScript("hoshiReader.calculateProgress()") as? Double ?? 0
            XCTAssertEqual(place, 4_200 / 6_037, accuracy: 0.05, "\(continuous) \(vertical): the sentence took the page away")
        }
    }

    /// The audiobook moves the page, and the reader goes elsewhere before the page has answered. The
    /// answer then saved the sentence's place although the page showed the one the reader chose.
    @MainActor func testGoingElsewhereRightAfterASentenceSavesTheChosenPlace() async throws {
        for (continuous, vertical) in [(false, false), (false, true), (true, false), (true, true)] {
            let name = "\(continuous ? "scrolling" : "paged") \(vertical ? "vertical" : "horizontal")"
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: continuous, vertical: vertical, size: CGSize(width: 390, height: 760))
            defer { reader.close() }
            try await reader.listen(to: [(0, 10), (0, 1_500)])
            try await Task.sleep(for: .milliseconds(300))
            reader.read(sentence: 1)
            reader.model.jumpToCharacter(4_200)
            reader.deliver()
            try await Task.sleep(for: .milliseconds(700))
            let place = try await reader.page().evaluateJavaScript("hoshiReader.calculateProgress()") as? Double ?? 0
            XCTAssertEqual(place, 4_200 / 6_037, accuracy: 0.05, "\(name): the page shows another place")
            XCTAssertEqual(reader.model.currentProgress, 4_200 / 6_037, accuracy: 0.05, "\(name): another place was saved")

            // The next sentence is followed again.
            reader.read(sentence: 0)
            try await reader.settle("the next sentence, \(name)") { reader.model.currentProgress < 0.1 }
        }
    }

    /// In the background no frame is drawn. The next chapter of an audiobook must open there all the
    /// same, or the reading place stops following the audio until the app is in front again.
    @MainActor func testAnAudiobookGoesOnToTheNextChapterWhereNoFrameIsDrawn() async throws {
        for continuous in [false, true] {
            let name = continuous ? "scrolling" : "paged"
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter, Self.ordinaryChapter], continuous: continuous, vertical: false, size: CGSize(width: 390, height: 760))
            defer { reader.close() }
            try await reader.listen(to: [(0, 10), (1, 10), (1, 1_800)])
            try reader.page().configuration.userContentController.addUserScript(
                WKUserScript(source: "window.requestAnimationFrame = () => 0", injectionTime: .atDocumentStart, forMainFrameOnly: true))
            reader.read(sentence: 1)
            XCTAssertEqual(reader.model.index, 1, name)
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !reader.model.isLoading && !reader.model.sasayakiPlayer.chapterTransition }, object: nil)
            await fulfillment(of: [ready], timeout: 10)
            reader.read(sentence: 2)
            try await reader.settle("the place of the next sentence, \(name)") { reader.model.currentProgress > 0.2 }
        }
    }

    /// A place measured after the last step of a scroll is out of date once the reader went
    /// elsewhere or the page has a new size.
    @MainActor func testALateMeasurementOfAScrollDoesNotCountElsewhere() async throws {
        let paragraph = "<p>" + String(repeating: "ねこがほんをよんでいるあいだにあめがふりはじめてにわのきがゆっくりとゆれていました。", count: 60) + "</p>"
        for wait in [0, 30] {
            let reader = try await OpenBook(chapters: [paragraph + "<p id=\"target\">ここがもくてきちです。</p>" + paragraph], continuous: true, vertical: false,
                                            size: CGSize(width: 400, height: 640))
            defer { reader.close() }
            func scrollOn() async throws {
                let scroll = try reader.page().scrollView
                for _ in 0..<10 {
                    scroll.contentOffset.y += 12
                    try await Task.sleep(for: .milliseconds(16))
                }
                try await Task.sleep(for: .milliseconds(wait))
            }
            try await reader.scroll(views: 1)
            let link = try XCTUnwrap(URL(string: reader.root.appendingPathComponent("chapter0.xhtml").absoluteString + "#target"))
            let start = reader.model.currentProgress
            XCTAssertTrue(reader.model.jumpToLink(link))
            try await reader.settle("the link's target") { reader.model.currentProgress != start && !reader.model.isLoading }
            try await Task.sleep(for: .milliseconds(300))
            try await scrollOn()
            reader.model.navigateBackwards()
            reader.deliver()
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertNotNil(reader.model.forwardTarget, "\(wait) ms after a scroll: the way forward is gone")

            try await scrollOn()
            let place = reader.model.currentProgress
            try reader.foldNow(CGSize(width: 640, height: 420))
            try await Task.sleep(for: .milliseconds(500))
            try await reader.shown()
            XCTAssertEqual(reader.model.currentProgress, place, "\(wait) ms after a scroll: a fold moved the saved place")
        }
    }

    /// The native view and the page tell each other where they stand, so just after a scroll the page
    /// can be put back, or still report where it was. Both are played here at an exact moment.
    @MainActor func testAnEarlierPositionDoesNotReplaceTheOneScrolledTo() async throws {
        for vertical in [false, true] {
            let name = vertical ? "vertical" : "horizontal"
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: true, vertical: vertical, size: CGSize(width: 390, height: 760))
            defer { reader.close() }
            func run(_ script: String) async throws -> Double {
                let value = try await reader.page().callAsyncJavaScript(script + """
                    window.scrollTo(0, 0);
                    for (let frame = 0; frame < 5; frame++) await new Promise(resolve => requestAnimationFrame(resolve));
                    return hoshiReader.calculateProgress();
                    """, arguments: [:], in: nil, contentWorld: .page)
                return try XCTUnwrap(value as? Double)
            }
            let restored = try await run("await hoshiReader.restoreProgress(0.5);")
            XCTAssertEqual(restored, 0.5, accuracy: 0.02, "\(name): a restored place")
            // The page finds a sentence that opens with a reading by that element, others by a range.
            for element in [false, true] {
                let cue = try await run("""
                    await hoshiReader.restoreProgress(0);
                    for (let frame = 0; frame < 5; frame++) await new Promise(resolve => requestAnimationFrame(resolve));
                    const cues = Array.from({ length: 60 }, (_, index) => ({ id: 'cue' + index, start: 1500 + index, length: 1 }));
                    hoshiReader.applySasayakiCues(cues);
                    const cue = cues.find(cue => hoshiReader.cueTargets.get(cue.id)[0] instanceof Element === \(element));
                    hoshiReader.highlightSasayakiCue(cue.id, true);
                    """)
                XCTAssertEqual(cue, 0.25, accuracy: 0.03, "\(name): the audiobook's sentence, \(element ? "an element" : "a range")")
            }

            // The page moves on after the only event of a scroll was measured.
            try await reader.jump(toProgress: 0)
            let coordinator = try reader.scrollCoordinator(), scroll = try reader.page().scrollView
            scroll.delegate = nil
            coordinator.scrollViewDidScroll(scroll)
            _ = try await reader.page().evaluateJavaScript("window.scrollTo(\(vertical ? "-1500, 0" : "0, 1500")), 0")
            try await Task.sleep(for: .milliseconds(400))
            let shown = try await reader.page().evaluateJavaScript("hoshiReader.calculateProgress()") as? Double ?? 0
            XCTAssertGreaterThan(shown, 0.05, name)
            XCTAssertEqual(reader.model.currentProgress, shown, accuracy: 0.001, "\(name): the place after a scroll")
        }
    }

    /// The way forward after going back from a link takes a line of the header when the title is
    /// hidden. The next swipe ends it. The page got that line at once, was laid out for it and
    /// stood where the swipe had begun.
    @MainActor func testTheFirstSwipeAfterGoingBackTurnsThePage() async throws {
        let paragraph = "<p>" + String(repeating: "ねこがほんをよんでいるあいだにあめがふりはじめてにわのきがゆっくりとゆれていました。", count: 60) + "</p>"
        for vertical in [false, true] {
            let name = vertical ? "vertical" : "horizontal"
            let reader = try await OpenBook(chapters: [paragraph + "<p id=\"target\">ここがもくてきちです。</p>" + paragraph, paragraph],
                                            continuous: false, vertical: vertical, size: CGSize(width: 400, height: 640), showsTitle: false)
            defer { reader.close() }
            func swipeForward(_ coordinator: ReaderWebView.Coordinator) {
                if vertical { coordinator.handleSwipeRight(UISwipeGestureRecognizer()) } else { coordinator.handleSwipeLeft(UISwipeGestureRecognizer()) }
            }
            func followAndReturn() async throws {
                let link = try XCTUnwrap(URL(string: reader.root.appendingPathComponent("chapter0.xhtml").absoluteString + "#target"))
                let start = reader.model.currentProgress
                XCTAssertTrue(reader.model.jumpToLink(link))
                try await reader.settle("the link's target") { reader.model.currentProgress != start && !reader.model.isLoading }
                try await Task.sleep(for: .milliseconds(300))
                reader.model.navigateBackwards()
                try await reader.settle("the way back") { reader.model.currentProgress == start && !reader.model.isLoading }
                try await Task.sleep(for: .milliseconds(300))
                try await reader.shown()
                XCTAssertNotNil(reader.model.forwardTarget, name)
            }
            let full = try reader.page().bounds.height
            try await reader.turnPage()
            try await followAndReturn()
            let before = try await reader.place(), layout = try reader.layout(), height = try reader.page().bounds.height
            XCTAssertLessThan(height, full, "\(name): without a line for the way forward this proves nothing")
            swipeForward(try reader.pageCoordinator())
            try await reader.settle("the way forward to go") { reader.model.forwardTarget == nil }
            try await Task.sleep(for: .milliseconds(300))
            try await reader.shown()
            let after = try await reader.place()
            XCTAssertGreaterThan(after, before + 100, "\(name): the swipe turned no page")
            XCTAssertEqual(try reader.layout(), layout, "\(name): the swipe gave the page a new size")

            // The line goes with the chapter.
            reader.model.bridge.updateProgress(1)
            reader.model.currentProgress = 1
            reader.send(.restoreProgress(1))
            try await Task.sleep(for: .milliseconds(300))
            try await followAndReturn()
            swipeForward(try reader.pageCoordinator())
            try await reader.settle("the next chapter") { reader.model.index == 1 && !reader.model.isLoading }
            XCTAssertNil(reader.model.forwardTarget, "\(name): after a chapter turn")
            XCTAssertEqual(try reader.page().bounds.height, full, "\(name): the page gets the line back")
        }
    }

    /// A page whose process keeps ending is given up after a few tries. A fold used to open it in a
    /// new view, which is one more try, and still has to be one.
    @MainActor func testAFoldLoadsAPageThatWasGivenUp() async throws {
        let end = NSSelectorFromString("_killWebContentProcessAndResetState")
        for continuous in [false, true] {
            let name = continuous ? "scrolling" : "paged"
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: continuous, vertical: true, size: CGSize(width: 390, height: 760))
            defer { reader.close() }
            if continuous { try await reader.scroll(views: 2) } else { try await reader.turnPage(); try await reader.turnPage() }
            let page = try reader.page(), saved = reader.model.currentProgress
            guard page.responds(to: end) else { return print("no test switch for ending the page process") }
            var time: TimeInterval = 100
            let recovery = LostPageRecovery(clock: { time })
            if continuous { try reader.scrollCoordinator().recovery = recovery } else { try reader.pageCoordinator().recovery = recovery }
            while recovery.shouldReload(visible: true) {}
            page.perform(end)
            try await Task.sleep(for: .milliseconds(700))
            let given = try? await page.evaluateJavaScript("hoshiReader.isOpen") as? Bool
            XCTAssertNotEqual(given, true, "\(name): the page was loaded again, which proves nothing here")
            try reader.foldNow(CGSize(width: 900, height: 640))
            try await reader.settle("the page to come back, \(name)") {
                try await (try? reader.page().evaluateJavaScript("hoshiReader.isOpen && !hoshiReader.pendingPlace") as? Bool) == true && reader.page().alpha == 1
            }
            XCTAssertEqual(reader.model.currentProgress, saved, name)
            let place = try await reader.place()
            XCTAssertGreaterThan(place, 100, "\(name): it must open at the saved place")
            time += 31
            XCTAssertFalse(recovery.becameVisible(), "\(name): it would be loaded once more when the app is opened again")
        }
    }

    /// On an iPhone Duo the page grows into its new size over many frames. If that took longer than
    /// half a second, the page was laid out for the size it had by then, and stayed that way.
    @MainActor func testAPageThatGrowsSlowlyIsLaidOutAtItsFullSize() async throws {
        for continuous in [false, true] {
            let name = continuous ? "scrolling" : "paged"
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: continuous, vertical: false, size: CGSize(width: 400, height: 640))
            defer { reader.close() }
            func missingWhenLaidOut(growing: Bool) async throws -> Int {
                let value = try await reader.page().callAsyncJavaScript("""
                    const full = hoshiReader.viewportSize, refit = hoshiTextLayout.resize;
                    let missing = 90, atRefit = null;
                    hoshiReader.viewportSize = function () {
                        const size = full.call(this);
                        return { width: size.width - missing, height: size.height };
                    };
                    hoshiTextLayout.resize = function (reader) { atRefit = missing; missing = 0; refit.call(this, reader); };
                    const grow = () => { if (growing && missing > 0) missing--; if (atRefit === null) requestAnimationFrame(grow); };
                    grow();
                    await hoshiReader.resize(hoshiReader.layout, hoshiReader.pageWidth, hoshiReader.pageHeight, { fragment: null, progress: 0 });
                    hoshiReader.viewportSize = full; hoshiTextLayout.resize = refit;
                    return atRefit;
                    """, arguments: ["growing": growing], in: nil, contentWorld: .page)
                return try XCTUnwrap(value as? Int, "\(name): never laid out")
            }
            let grown = try await missingWhenLaidOut(growing: true)
            XCTAssertEqual(grown, 0, "\(name): laid out before it had its size")
            // A page that never gets there is still shown.
            let stuck = try await missingWhenLaidOut(growing: false)
            XCTAssertEqual(stuck, 90, name)
        }
    }

    /// A fold that comes while a chapter loads is no concern of the page it replaces. The new
    /// chapter takes the size that the reader has by then, and stays hidden until it has.
    @MainActor func testAFoldWhileAChapterLoadsWaitsForTheChapter() async throws {
        for continuous in [true, false] {
            let name = continuous ? "scrolling" : "paged", folded = CGSize(width: 390, height: 760)
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: continuous, vertical: true, size: CGSize(width: 900, height: 640))
            defer { reader.close() }
            let page = try reader.page(), url = try XCTUnwrap(page.url)
            if continuous { try reader.scrollCoordinator().load(url, in: page) } else { try reader.pageCoordinator().load(url, in: page) }
            let layout = try reader.layout()
            try reader.foldNow(folded)
            XCTAssertEqual(page.bounds.size, try reader.page().bounds.size)
            XCTAssertEqual(try reader.layout(), layout, "\(name): the page that is being replaced was laid out")
            XCTAssertEqual(page.alpha, 0, name)
            try await reader.shown()
            let shown = try await reader.appearance()
            reader.close(deletingBook: false)
            let opened = try await OpenBook(reopening: reader.root, continuous: continuous, vertical: true, size: folded)
            defer { opened.close() }
            let fresh = try await opened.appearance()
            XCTAssertEqual(shown, fresh, name)
        }
    }

    /// iPadOS turns an app it has put in the background to take pictures of it. The page stays
    /// visible for those, saves nothing, and is laid out once the reader is back in front.
    @MainActor func testAPageTurnedInTheBackgroundIsLaidOutWhenTheReaderReturns() async throws {
        for continuous in [false, true] {
            let name = continuous ? "scrolling" : "paged"
            let reader = try await OpenBook(chapters: [Self.ordinaryChapter], continuous: continuous, vertical: true, size: CGSize(width: 744, height: 1000))
            defer { reader.close() }
            if continuous { try await reader.scroll(views: 3) } else { for _ in 0..<3 { try await reader.turnPage() } }
            // A finger leaves a scrolling page between two lines. Laying it out aligns it to one.
            if continuous {
                try await reader.resize(CGSize(width: 1000, height: 744))
                try await reader.resize(CGSize(width: 744, height: 1000))
            }
            let page = try reader.page(), before = try await reader.appearance(), saved = reader.model.currentProgress
            func setBackground(_ value: Bool) throws {
                if continuous { try reader.scrollCoordinator().isInBackground = { _ in value } } else { try reader.pageCoordinator().isInBackground = { _ in value } }
            }
            try setBackground(true)
            for size in [CGSize(width: 1000, height: 744), CGSize(width: 744, height: 1000), CGSize(width: 1000, height: 744)] {
                let layout = try reader.layout()
                try reader.foldNow(size)
                // A page in the background does not answer, so it must not even be asked.
                XCTAssertEqual(page.alpha, 1, "\(name): the picture would be blank")
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(try reader.layout(), layout, name)
            }
            XCTAssertEqual(reader.model.currentProgress, saved, name)
            reader.setSize(CGSize(width: 744, height: 1000))
            try await Task.sleep(for: .milliseconds(100))
            try setBackground(false)
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await reader.shown()
            let after = try await reader.appearance()
            XCTAssertEqual(after, before, name)
            XCTAssertEqual(reader.model.currentProgress, saved, name)
            // The reader works as before.
            if continuous { try await reader.scroll(views: 5) } else { try await reader.turnPage() }
            XCTAssertNotEqual(reader.model.currentProgress, saved, name)
        }
    }

    /// Swipes made faster than the page answers turn one chapter, not one each.
    @MainActor func testFastSwipesAtAChapterEndTurnOneChapter() async throws {
        let chapters = (1...6).map { "<p>みじかいしょうの\($0)ばんめです。</p>" }
        let reader = try await OpenBook(chapters: chapters, continuous: false, vertical: false, size: CGSize(width: 400, height: 640))
        defer { reader.close() }
        let gesture = UISwipeGestureRecognizer()
        for _ in 0..<3 { try reader.pageCoordinator().handleSwipeLeft(gesture) }
        try await reader.settle("the chapter to turn") { reader.model.index > 0 }
        // The old page has not been replaced yet, so this swipe has nothing to turn.
        try reader.pageCoordinator().handleSwipeLeft(gesture)
        try await Task.sleep(for: .milliseconds(1_000))
        try await reader.shown()
        XCTAssertEqual(reader.model.index, 1, "forward")
        try reader.pageCoordinator().handleSwipeLeft(gesture)
        try await reader.settle("a later swipe to turn the next chapter") { reader.model.index == 2 }
        try await Task.sleep(for: .milliseconds(1_000))
        try await reader.shown()
        for _ in 0..<2 { try reader.pageCoordinator().handleSwipeRight(gesture) }
        try await Task.sleep(for: .milliseconds(1_000))
        try await reader.shown()
        XCTAssertEqual(reader.model.index, 1, "backward")
    }

    /// A fold that comes while a link is being followed must still lead to the link's target, not
    /// to the start of its chapter or to the page the link was on.
    @MainActor func testLinkTargetSurvivesAFoldWhileItsChapterOpens() async throws {
        let paragraph = "<p>" + String(repeating: "ねこがほんをよんでいるあいだにあめがふりはじめてにわのきがゆっくりとゆれていました。", count: 60) + "</p>"
        for continuous in [true, false] {
            let name = continuous ? "scrolling" : "paged"
            let reader = try await OpenBook(chapters: [paragraph, paragraph + "<p id=\"target\">ここがもくてきちです。</p>" + paragraph],
                                            continuous: continuous, vertical: false, size: CGSize(width: 400, height: 640))
            defer { reader.close() }
            let old = try reader.page()
            let link = try XCTUnwrap(URL(string: reader.root.appendingPathComponent("chapter1.xhtml").absoluteString + "#target"))
            XCTAssertTrue(reader.model.jumpToLink(link))
            try await reader.settle("the chapter to start opening") { old.alpha == 0 }
            let opening = try reader.page()
            try reader.foldNow(CGSize(width: 640, height: 420))
            while reader.model.isLoading, opening.alpha == 0 { try await Task.sleep(for: .milliseconds(1)) }
            XCTAssertFalse(reader.model.isLoading, "\(name): the chapter was shown before it was laid out")
            try await reader.shown()
            XCTAssertEqual(reader.model.index, 1, name)
            // Both start sentences are 2,520 characters before the target.
            let place = try await reader.place()
            XCTAssertEqual(Double(place), 2_520, accuracy: 400, "\(name): the page must show the link's target")
            try await reader.settle("the target to be saved") { reader.model.currentProgress > 0.4 }
            // Once there, the page is an ordinary place again: a later fold must not return to it.
            XCTAssertNil(reader.model.bridge.fragment, name)

            // A link inside the chapter that is already open keeps its target in the same way.
            for delay in [0, 5, 20, 60] {
                try await reader.jump(toProgress: 0)
                XCTAssertTrue(reader.model.jumpToLink(link))
                try await Task.sleep(for: .milliseconds(delay))
                try await reader.resize(delay == 5 || delay == 60 ? CGSize(width: 640, height: 420) : CGSize(width: 400, height: 640))
                try await reader.settle("the target to be saved") { reader.model.currentProgress > 0.4 }
                let place = try await reader.place()
                XCTAssertEqual(Double(place), 2_520, accuracy: 400, "\(name): folded \(delay) ms after the tap")
                XCTAssertNil(reader.model.bridge.fragment, name)
            }
        }
    }

    /// iOS discards a page's process while the app waits in the background. The paged reader must
    /// come back at the reader's last saved page, and a swipe on the page that is gone or still
    /// loading must never count as the end of the chapter: that saved the next chapter as the
    /// reading position.
    @MainActor func testPagedReaderReturnsToItsPageWhenThePageProcessEndsAndADeadPageCannotTurnTheChapter() async throws {
        let paragraph = "<p>\n  私は<ruby>日本語<rt>にほんご</rt></ruby>の本を毎日少しずつ読みます。次の文章もみんなで一緒に楽しく読みましょう。今日はとても良い天気ですね。\n</p>\n"
        let reader = try PagedReader(document: "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Chapter</title></head><body>\n"
            + String(repeating: paragraph, count: 120) + "</body></html>", progress: 0.5)
        defer { reader.close() }
        let events = reader.events, pageSize = reader.pageSize
        try await reader.settle("the chapter to be shown") { events.restores == 1 }
        let page = try reader.page()

        let opened = try await reader.offset()
        XCTAssertGreaterThan(opened, 0, "half-way through a chapter is not its first page")
        XCTAssertEqual(opened.truncatingRemainder(dividingBy: pageSize), 0)
        try reader.swipeForward()
        try await reader.settle("the page turn to be saved") { events.saved.count == 1 }
        let turned = try await reader.offset()
        XCTAssertEqual(turned, opened + pageSize)

        // What WebKit calls when the page's process has ended.
        try reader.coordinator().webViewWebContentProcessDidTerminate(page)
        try await reader.settle("the chapter to be loaded again") { events.restores == 2 }
        let reloaded = try await reader.offset()
        XCTAssertEqual(reloaded, turned, "the page read last, not the one the chapter was opened at")
        XCTAssertEqual(events.chapterTurns, 0)

        // The same with the process really gone, where WebKit's test-only switch exists. A swipe
        // meanwhile gets no answer from the page, or reaches the chapter while it is loading.
        let end = NSSelectorFromString("_killWebContentProcessAndResetState")
        if page.responds(to: end) {
            page.perform(end)
            try reader.swipeForward()
            try await reader.settle("the chapter to come back after its process ended") { events.restores == 3 }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(events.chapterTurns, 0, "a page that cannot answer is not the end of its chapter")
            let recovered = try await reader.offset()
            XCTAssertEqual(recovered, turned + pageSize * Double(events.saved.count - 1))
        } else {
            print("no test switch for ending the page process; only the reload was exercised")
        }
    }

    /// A spine item that is not an HTML document, such as a bare SVG image or XHTML without its
    /// namespace, has no head or body for the reader to prepare. Its page used to stay hidden for
    /// good. It is shown as it is, and since it has no pages of its own a swipe leaves it.
    @MainActor func testASpineItemThatIsNotHTMLIsShownAndASwipeLeavesIt() async throws {
        let reader = try PagedReader(document: "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 10 10\"><rect width=\"10\" height=\"10\"/></svg>", progress: 0)
        defer { reader.close() }
        let events = reader.events
        try await reader.settle("the document to be shown") { events.restores == 1 }
        let page = try reader.page()
        XCTAssertEqual(page.alpha, 1)
        // It has no text to lay out for a new size, and must not stay hidden waiting for that.
        reader.resize(CGSize(width: 700, height: 390))
        try await reader.settle("the new size") { page.bounds.width == 700 }
        try await reader.settle("the document to be shown again") { page.alpha == 1 }
        XCTAssertTrue(try reader.page() === page)
        try reader.swipeForward()
        try await reader.settle("the swipe to leave the document") { events.chapterTurns == 1 }
        XCTAssertTrue(events.saved.isEmpty, "a document without pages saves no place")
    }

    /// Blur Images hides an illustration until it is tapped, and that tap is not also a tap on
    /// the page. The next tap opens the picture full screen. Paragraph Spacing sets the gap
    /// between paragraphs along the way the text grows.
    @MainActor func testBlurredImagesClearOnTheirOwnTapAndParagraphsKeepTheChosenGap() async throws {
        let defaults = UserDefaults.standard
        let keys = ["blurImages", "layoutAdvanced", "paragraphSpacing"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            ReaderPreferencesStore.shared.reset()
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(true, forKey: "blurImages"); defaults.set(true, forKey: "layoutAdvanced"); defaults.set(1.5, forKey: "paragraphSpacing")
        ReaderPreferencesStore.shared.reset()
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300), format: format).image { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
        }
        let pictureData = try XCTUnwrap(picture.pngData())
        let inlineSource = "data:image/png;base64," + pictureData.base64EncodedString()
        let small = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20), format: format).image { _ in }
        let gaiji = "data:image/png;base64," + (try XCTUnwrap(small.pngData())).base64EncodedString()
        let reader = try PagedReader(document: "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Chapter</title></head><body>"
            + "<p id=\"first\">一つ目の段落です。<img id=\"gaiji\" src=\"\(gaiji)\"/></p><p id=\"second\">二つ目の段落です。</p><p><img id=\"picture\" src=\"picture.png\"/></p><p><img id=\"inline\" src=\"\(inlineSource)\"/></p></body></html>",
            progress: 0, files: ["picture.png": pictureData])
        defer { reader.close() }
        let events = reader.events
        try await reader.settle("the chapter to be shown") { events.restores == 1 }
        let page = try reader.page()
        func value(_ script: String) async throws -> String {
            let result = try await page.evaluateJavaScript("String(\(script))")
            return try XCTUnwrap(result as? String)
        }
        let blurred = try await value("document.getElementById('picture').classList.contains('blurred') + ' ' + getComputedStyle(document.getElementById('picture')).filter")
        XCTAssertEqual(blurred, "true blur(24px)")
        let inline = try await value("document.getElementById('gaiji').classList.contains('blurred')")
        XCTAssertEqual(inline, "false", "small inline pictures stand in for characters and stay readable")
        let tapped = try await value("""
            (() => { let reached = false; document.body.addEventListener('click', () => { reached = true; }, { once: true });
                     document.getElementById('picture').click();
                     return document.getElementById('picture').classList.contains('blurred') + ' ' + reached; })()
            """)
        XCTAssertEqual(tapped, "false false")
        XCTAssertTrue(events.pictures.isEmpty, "the tap that uncovers a picture does not also open it")
        _ = try await value("(document.getElementById('picture').click(), document.getElementById('inline').click(), document.getElementById('inline').click(), 0)")
        try await reader.settle("the picture to be opened") { !events.pictures.isEmpty }
        XCTAssertEqual(events.pictures.map(\.lastPathComponent), ["picture.png"], "a picture drawn from inline data has no file to open")
        XCTAssertTrue(try XCTUnwrap(events.pictures.first).isFileURL)
        let gap = try await value("""
            (() => { const style = getComputedStyle(document.getElementById('second'));
                     const sides = \(reader.vertical) ? [style.marginRight, style.marginLeft] : [style.marginTop, style.marginBottom];
                     return sides.map(side => parseFloat(side) / parseFloat(style.fontSize)).join(' '); })()
            """)
        XCTAssertEqual(gap, "1.5 1.5")
        XCTAssertEqual(ReaderTextStyle.paragraphSpacingCSS(nil, verticalWriting: true), "")
        XCTAssertEqual(ReaderTextStyle.paragraphSpacingCSS(0, verticalWriting: false), "p { margin-top: 0.0em !important; margin-bottom: 0.0em !important; }")
    }

    @MainActor private func waitUntil(_ condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Reader lifecycle did not settle")
    }

    @MainActor private func makeBook(_ root: URL) throws {
        let files = [
            "META-INF/container.xml": "<container><rootfiles><rootfile full-path=\"content.opf\"/></rootfiles></container>",
            "content.opf": """
            <package xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>Lifetime fixture</dc:title></metadata>
            <manifest><item id="chapter" href="chapter.xhtml" media-type="application/xhtml+xml"/>
            <item id="nav" href="toc.ncx" media-type="application/x-dtbncx+xml"/></manifest>
            <spine toc="nav"><itemref idref="chapter"/></spine></package>
            """,
            "toc.ncx": """
            <ncx><docTitle><text>Lifetime fixture</text></docTitle><navMap>
            <navPoint id="chapter"><navLabel><text>Chapter one</text></navLabel><content src="chapter.xhtml"/></navPoint>
            </navMap></ncx>
            """,
            "chapter.xhtml": "<!doctype html><html><head><meta charset=\"utf-8\"/></head><body><p>日本語を読みます。次の文章です。</p></body></html>"
        ]
        for (path, content) in files {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: file, atomically: true, encoding: .utf8)
        }
        let document = try EPUBParser().parse(documentAt: root)
        try BookStorage.save(BookProcessor.process(document: document), inside: root, as: FileNames.bookinfo)
    }
}
