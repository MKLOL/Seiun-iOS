import EPUBKit
import SwiftUI
import WebKit
import XCTest
@testable import Sui_Manga

nonisolated final class ReaderLifetimeTests: XCTestCase {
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
            let reader = ReaderWebView(userConfig: config, viewSize: size, bridge: bridge, readAccessRoot: root, textColor: nil,
                sasayakiTextColor: .yellow, sasayakiBackgroundColor: .black,
                onNextChapter: { events.chapterTurns += 1; return false },
                onPreviousChapter: { events.chapterTurns += 1; return false },
                // As the reader's model does: the saved place is where a lost page is loaded again.
                onSaveBookmark: { events.saved.append($0); bridge.updateProgress($0) },
                onInternalLink: { _ in false }, onInternalJump: { _ in }, onTextSelected: { _ in nil },
                onTapOutside: {}, onPageTurn: {}, onRestoreCompleted: { events.restores += 1 },
                onHighlightCreated: { _, _ in }, onImageTapped: { events.pictures.append($0) })
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            previous = scene.windows.first(where: \.isKeyWindow)
            window = UIWindow(windowScene: scene)
            host = UIHostingController(rootView: AnyView(reader.frame(width: size.width, height: size.height)))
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
        private let book: BookMetadata
        private let window: UIWindow
        private let host: UIHostingController<AnyView>
        private let previous: UIWindow?
        private static let settings = ["continuousMode", "verticalWriting", "fontSize"]
        private let savedSettings = OpenBook.settings.map { UserDefaults.standard.object(forKey: $0) }

        /// [root] reopens a book an earlier reader left there, at its saved place.
        init(chapters: [String] = [], reopening root: URL? = nil, continuous: Bool, vertical: Bool, size: CGSize) async throws {
            let folder = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("open-book-\(UUID())", isDirectory: true)
            if root == nil { try Self.write(chapters, to: folder) }
            self.root = folder
            UserDefaults.standard.set(continuous, forKey: "continuousMode")
            UserDefaults.standard.set(vertical, forKey: "verticalWriting")
            // How much text a page holds must not depend on a size an earlier test left behind.
            UserDefaults.standard.set(22, forKey: "fontSize")
            ReaderPreferencesStore.shared.reset()
            book = BookMetadata(title: "Open book", cover: nil, folder: folder.lastPathComponent, lastAccess: .now, contentType: .epub)
            model = ReaderViewModel(book: book, document: try EPUBParser().parse(documentAt: folder), rootURL: folder,
                enableStatistics: false, autostartStatistics: false, showSentenceTranslations: false,
                usageLog: UsageLog(directory: folder.appendingPathComponent("usage")))
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            previous = scene.windows.first(where: \.isKeyWindow)
            window = UIWindow(windowScene: scene)
            let container = UIViewController()
            host = UIHostingController(rootView: AnyView(ReaderView(viewModel: model).environment(UserConfig())))
            container.addChild(host)
            host.view.frame = CGRect(origin: .zero, size: size)
            container.view.addSubview(host.view)
            host.didMove(toParent: container)
            window.rootViewController = container
            window.makeKeyAndVisible()
            try await shown()
        }

        private static func write(_ chapters: [String], to root: URL) throws {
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

        /// Waits for a page other than [old] that has finished opening.
        func shown(after old: WKWebView? = nil) async throws {
            try await settle("the page to be shown") {
                guard let page = self.webView(in: self.host.view), page !== old, page.alpha == 1, !self.model.isLoading else { return false }
                return (page.navigationDelegate as? ScrollReaderWebView.Coordinator)?.isRestoring != true
            }
        }

        func resize(_ size: CGSize) async throws {
            let old = try page()
            host.view.frame = CGRect(origin: .zero, size: size)
            try await shown(after: old)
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
                const at = vertical ? document.caretRangeFromPoint(innerWidth - 24, innerHeight / 2)
                                    : document.caretRangeFromPoint(innerWidth / 2, 24);
                if (!at) return -1;
                const before = document.createRange();
                before.setStart(document.body, 0);
                before.setEnd(at.startContainer, at.startOffset);
                return before.toString().length;
                """, arguments: [:], in: nil, contentWorld: .page)
            return try XCTUnwrap(value as? Int)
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
                let moved = try await self.page().evaluateJavaScript(vertical ? "-scrollX / innerWidth" : "scrollY / innerHeight")
                return abs((moved as? Double ?? 0) - views) < 0.05
            }
            coordinator.scrollViewDidEndDecelerating(scroll)
            try await settle("the place to be saved") { self.model.currentProgress != before }
            try await Task.sleep(for: .milliseconds(200))
        }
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
                    return Array.from(document.querySelectorAll('rt')).filter(rt => {
                        const box = rt.getClientRects()[0], base = rt.parentElement.getClientRects()[0];
                        return vertical ? base.right <= innerWidth && base.right > innerWidth - 20 && box.right > innerWidth + 1
                                        : base.top >= 0 && base.top < 20 && box.top < -1;
                    }).length;
                    """, arguments: ["vertical": vertical], in: nil, contentWorld: .page)
                XCTAssertEqual(cut as? Int, 0, "\(name): the top line's furigana is cut off at \(size)")
            }
            _ = try await reader.page().callAsyncJavaScript("""
                const width = innerWidth;
                Object.defineProperty(window, 'innerWidth', { value: 980, configurable: true, writable: true });
                await window.hoshiReader.restoreProgress(progress);
                window.innerWidth = width;
                """, arguments: ["progress": reader.model.currentProgress], in: nil, contentWorld: .page)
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
                try await reader.pageCoordinator().saveBookmark()
                XCTAssertTrue(reader.model.nextChapter())
            }
            XCTAssertEqual(reader.model.index, 1, name)
            try await reader.shown(after: nil)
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

    /// A fold rebuilds the page. One that comes while a link opens another chapter must still lead
    /// to the link's target, not to the start of its chapter.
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
            try await reader.resize(CGSize(width: 640, height: 420))
            XCTAssertEqual(reader.model.index, 1, name)
            // Both start sentences are 2,520 characters before the target.
            let place = try await reader.place()
            XCTAssertEqual(Double(place), 2_520, accuracy: 400, "\(name): the page must show the link's target")
            try await reader.settle("the target to be saved") { reader.model.currentProgress > 0.4 }
            // Once there, the page is an ordinary place again: a later fold must not return to it.
            XCTAssertNil(reader.model.bridge.fragment, name)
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
