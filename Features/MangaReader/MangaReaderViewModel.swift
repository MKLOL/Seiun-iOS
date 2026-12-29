//
//  MangaReaderViewModel.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  State + behaviour for the mokuro manga reader screen: parses the MokuroBook, owns the page
//  index, builds + loads per-page HTML, drives the shared dictionary popups (reusing
//  LookupEngine + the EPUB PopupItem model), and persists a debounced page-index bookmark.
//

import SwiftUI
import CHoshiDicts
import CxxStdlib

/// Look up the short, local lesson glossary without swapping out the shared
/// engine. Prefer the reader's own dictionaries for equally complete matches.
nonisolated enum WelcomeGlossary {
    @concurrent static func supplement(_ ordinary: LookupSnapshot, from path: URL,
                                       text: String, maxResults: Int, scanLength: Int) async -> LookupSnapshot {
        guard maxResults > 0, scanLength > 0, !Task.isCancelled else { return ordinary }
        let scan = JapaneseTap.scan(text, limit: scanLength)
        let matched = ordinary.results.first.map { cxxStringToSwift($0.matched) } ?? ""
        guard scan.count > matched.count, matched.isEmpty || scan.hasPrefix(matched),
              DictionaryDownloads.isImportedDictionary(at: path) else { return ordinary }
        var query = DictionaryQuery()
        query.add_term_dict(std.string(path.path(percentEncoded: false)))
        var deinflector = Deinflector()
        return withUnsafeMutablePointer(to: &query) { query in
            withUnsafeMutablePointer(to: &deinflector) { deinflector in
                let lookup = Lookup(&query.pointee, &deinflector.pointee)
                let hits = lookup.lookup(std.string(scan), 1, scanLength)
                guard let best = Array(hits).first, cxxStringToSwift(best.matched).count > matched.count else {
                    return ordinary
                }
                return LookupSnapshot(results: [best] + ordinary.results.prefix(maxResults - 1), styles: ordinary.styles)
            }
        }
    }
}

@Observable
@MainActor
final class MangaReaderViewModel {
    private(set) var metadata: BookMetadata
    private let usageLog: UsageLog
    private enum Presentation { case initial, visible, covered, closed }
    @ObservationIgnored private var presentation = Presentation.initial
    let startupTrace: MangaStartupTrace

    private(set) var book: MokuroBook?
    private(set) var bookRoot: URL?
    private(set) var isWelcomeManga = false
    private(set) var isReady = false
    private(set) var errorMessage: String?

    var pageIndex = 0
    var viewportSize: CGSize = .zero

    /// Per-book preference (persisted in UserDefaults) to show two pages side by side. Toggled from
    /// the reader's options menu. The spread only actually renders in landscape (`isLandscape`).
    var twoPageEnabled: Bool {
        didSet { UserDefaults.standard.set(twoPageEnabled, forKey: Self.twoPageKey(metadata.id)) }
    }
    /// Set by the view from the live geometry; a spread needs the extra horizontal room.
    var isLandscape: Bool = false
    /// Whether a two-page spread should render right now: enabled for this book, in landscape, and
    /// the volume has more than one page.
    var twoPageActive: Bool { twoPageEnabled && isLandscape && (book?.pages.count ?? 0) > 1 }

    static func savedTwoPagePreference(for id: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: twoPageKey(id))
    }

    private static func twoPageKey(_ id: UUID) -> String { "mangaTwoPage.\(id.uuidString)" }

    /// The right/earlier page index of the spread containing `index`: pages pair (0,1),(2,3),…, the
    /// earlier page on the right (right-to-left reading), so the spread starts on an even index.
    static func spreadStart(_ index: Int) -> Int { index - (index % 2) }

    /// The bookmark can point at either half of a spread. OCR block IDs use
    /// zero-based p{page}b{block} addresses, while the usage log is one-based.
    func usagePage(for blockID: String?) -> Int {
        guard twoPageActive, let blockID else { return pageIndex + 1 }
        let partner = pageIndex.isMultiple(of: 2) ? pageIndex + 1 : pageIndex - 1
        let prefix = "p\(partner)b"
        guard partner < pageCount, blockID.hasPrefix(prefix),
              UInt(blockID.dropFirst(prefix.count)) != nil else { return pageIndex + 1 }
        return partner + 1
    }

    /// Shared dictionary popups, mirroring `ReaderViewModel.popups`.
    private(set) var popups: [PopupItem] = []

    /// Reading statistics tracker (page/time based). `nil` until the book loads.
    private(set) var usage: ReaderUsageSession?
    let statisticsOrigin = UUID()
    private(set) var statistics: MangaStatisticsTracker?
    @ObservationIgnored private var pageCharacters: [Int]?
    private var pagesRead = 0
    private var resumeTracking = false
    private(set) var sessionCharacters = 0
    private(set) var textStatistics: [MangaTextStatistic] = []
    var todayCharacters: Int { statistics?.textTotal(textStatistics) ?? 0 }
    var allTimeCharacters: Int { textStatistics.reduce(0) { StatisticsNumbers.adding($0, $1.charactersRead) } }


    private var bookmarkSaveTask: Task<Void, Never>?
    private var pendingBookmarkPage: Int?
    private let bookmarkDebounce: Duration = .milliseconds(400)
    private var positionSession: ReadingPositionSession?

    /// Off-main LRU cache of generated page HTML + warmed adjacent image files. The live page
    /// reuses HTML the adjacent-page preloader already built; see `MangaPageRenderCache`.
    private let imageLoader = MangaImageLoader()
    private let renderCache: MangaPageRenderCache
    /// Tracks the most recent preload so a fast second page turn cancels the prior preload.
    private var preloadTask: Task<Void, Never>?
    /// Bumped on every `renderCurrentPage`; lets a slow build for a stale page be discarded if a
    /// newer render started in the meantime (the user flicked again before the build finished).
    private var renderGeneration = 0

    // The old WebKit document remains ready during a page-turn snapshot and
    // while the new HTML is being built. Only crop pages in the matching load.
    private var cropDocument: (page: Int, spread: Bool, pages: Range<Int>)?
    var cropPages: Range<Int> {
        guard let cropDocument, cropDocument.page == pageIndex,
              cropDocument.spread == twoPageActive else { return 0..<0 }
        return cropDocument.pages
    }

    var pageCount: Int { book?.pages.count ?? 0 }
    var title: String? { book?.title ?? metadata.title }

    // A deliberate tutorial launch starts at the greeting. Keep the shelf bookmark intact
    // until the reader actually turns a page, even if a sync finishes in the meantime.
    private var awaitingTutorialTurn: Bool

    init(metadata: BookMetadata, replayTutorial: Bool = false, usageLog: UsageLog = .shared) {
        self.usageLog = usageLog
        self.awaitingTutorialTurn = replayTutorial
        self.metadata = metadata
        self.startupTrace = MangaStartupTrace.forOpeningBook(metadata.id)
        self.renderCache = MangaPageRenderCache(imageLoader: imageLoader)
        self.twoPageEnabled = Self.savedTwoPagePreference(for: metadata.id)
        startupTrace.mark("model_created")
    }

    // A full-screen text preview hides the page without releasing the book to sync.
    func appear() {
        guard presentation != .closed else { return }
        if presentation == .initial { HttpSyncActiveBooks.open(syncId(for: metadata)) }
        presentation = .visible
        if UIApplication.shared.applicationState == .active { resumeStatistics() }
    }

    func covered() {
        guard presentation == .visible else { return }
        presentation = .covered
        suspendStatistics()
    }

    func finishReading() -> Bool {
        guard presentation != .closed, presentation != .initial else { return false }
        presentation = .closed
        closePopups()
        flushPendingBookmark()
        suspendStatistics()
        usage?.close()
        cancelPreload()
        return true
    }

    // MARK: Loading

    func load(controller: MangaWebViewController, userConfig: UserConfig,
              bookmarkRefresh: (@MainActor (BookMetadata) async -> Void)? = nil) async {
        guard presentation != .closed, !isReady, errorMessage == nil else { return }
        controller.startupTrace = startupTrace
        startupTrace.mark("load_started")
        guard let booksDir = try? BookStorage.getBooksDirectory(), let folder = metadata.folder else {
            errorMessage = "Could not locate the manga book."
            return
        }
        let root = booksDir.appendingPathComponent(folder)
        // Parse off the main actor; return a Sendable tuple (the error reduced to its message so
        // no non-Sendable `Error` existential crosses the task boundary; `String` can't be a
        // `Result.Failure` since it isn't `Error`).
        startupTrace.mark("parse_started")
        let bookID = metadata.id
        let parsing = Task.detached(priority: .userInitiated) { () -> (book: MokuroBook?, demo: Bool, error: String?) in
            do {
                let book = try MokuroBookParser.shared.parse(bookRoot: root)
                return (book, WelcomeManga.matches(id: bookID, root: root), nil)
            } catch { return (nil, false, error.localizedDescription) }
        }
        // Opening reads the durable local winner without manufacturing a page-turn event.
        // Maps continue independently; the reader's lifetime notification subscription applies
        // a late winner, while the exchange rechecks local navigation before applying it.
        let openingMetadata = metadata
        Task { @MainActor [startupTrace] in
            startupTrace.mark("bookmark_refresh_started")
            if let bookmarkRefresh { await bookmarkRefresh(openingMetadata) }
            else { await HttpSyncManager.shared.syncBookmarksBeforeReading(book: openingMetadata) }
            startupTrace.mark("bookmark_refresh_finished")
        }
        let parsed = await parsing.value
        startupTrace.mark("parse_ready_on_main")
        guard !Task.isCancelled, presentation != .closed else { return }

        if let parsedBook = parsed.book {
            isWelcomeManga = parsed.demo
            book = parsedBook
            bookRoot = root
            controller.bookRootForScheme = root
            controller.imageLoader = imageLoader
            startupTrace.mark("image_loader_started")
            await imageLoader.configure(root: root, declaredPaths: Set(parsedBook.pages.map { $0.imagePath.trimmingPrefixSlash() }))
            startupTrace.mark("image_loader_finished")
            guard !Task.isCancelled, presentation != .closed else { return }
            // Mark this book as the most recently opened so "Recent" sort floats it to the front of
            // its shelf. Mirrors the EPUB reader (ReaderLoaderViewModel.loadBook); the bookshelf
            // re-reads metadata from disk on its next loadBooks().
            startupTrace.mark("metadata_started")
            metadata.lastAccess = Date()
            try? BookStorage.save(metadata, inside: root, as: FileNames.metadata)
            startupTrace.mark("metadata_finished")
            startupTrace.mark("position_started")
            if let id = syncId(for: metadata) { positionSession = ReadingPositionRepository.shared.open(bookId: id, root: root) }
            let restored = (positionSession?.initialBookmark ?? BookStorage.loadBookmark(root: root))?.chapterIndex ?? 0
            awaitingTutorialTurn = awaitingTutorialTurn && parsed.demo
            pageIndex = awaitingTutorialTurn ? 0 : max(0, min(restored, max(0, parsedBook.pages.count - 1)))
            startupTrace.mark("position_finished")
            isReady = true
            startupTrace.mark("statistics_started")
            setUpStatistics(title: parsedBook.title, root: root, userConfig: userConfig)
            startupTrace.mark("statistics_finished")
        } else {
            errorMessage = parsed.error ?? "Could not parse the manga."
        }
    }

    // MARK: Statistics

    private func setUpStatistics(title: String, root: URL, userConfig: UserConfig) {
        usage = ReaderUsageSession(book: metadata, log: usageLog)
        statistics = MangaStatisticsTracker(title: title, initialStatistics: ReadingStatisticsStore.reading(root: root), enabled: true,
                                            device: .current, trackPageDurations: true)
        textStatistics = ReadingStatisticsStore.text(root: root)
        // A slow load can finish after the app left the foreground; start when it returns.
        if presentation != .covered, UIApplication.shared.applicationState == .active {
            usage?.reading(true)
            statistics?.start(currentPage: pagesRead)
        } else {
            resumeTracking = true
        }
    }

    func toggleStatisticsTracking() {
        guard let tracker = statistics else { return }
        if tracker.isTracking { statistics?.pause(currentPage: pagesRead) }
        else { statistics?.start(currentPage: pagesRead) }
        usage?.reading(statistics?.isTracking == true)
        persistStatistics()
    }

    func suspendStatistics() {
        usage?.reading(false)
        // Resigning active can overlap a full-screen presentation. A second pause
        // must preserve the first one's decision about whether to resume.
        resumeTracking = resumeTracking || statistics?.isTracking == true
        statistics?.pause(currentPage: pagesRead)
        persistStatistics()
        if let root = bookRoot { HttpReadingStatisticsSync.shared.schedule(root: root, delay: .milliseconds(1500)) }
    }

    func resumeStatistics() {
        guard presentation != .covered, presentation != .closed else { return }
        if resumeTracking { statistics?.start(currentPage: pagesRead); usage?.reading(true) }
        resumeTracking = false
    }

    /// The book is immutable for this reader. Refresh other volumes only on opening the sheet.
    func loadForecast() async -> MangaForecast? {
        guard let book, let bookRoot else { return nil }
        let forecast = await MangaForecast.load(current: metadata, pages: book.pages, cached: pageCharacters,
                                                 directory: bookRoot.deletingLastPathComponent())
        guard !Task.isCancelled else { return nil }
        pageCharacters = forecast.pageCharacters
        return forecast
    }

    private func recordTurn(_ completed: Range<Int>) {
        guard statistics?.isTracking == true, !completed.isEmpty, let book else { return }
        pagesRead += completed.count
        let characters = completed.reduce(0) { sum, index in
            sum + (pageCharacters?[index] ?? book.pages[index].ocrCharacterCount)
        }
        // Keep OCR and time on the same writer for the whole reading session.
        let device = statistics?.device ?? ReadingDevice.current
        let day = MangaStatisticsTracker.dateKey(for: .now)
        let current = textStatistics.firstIndex { $0.dateKey == day && $0.deviceId == device.id }
        var row = current.map { textStatistics[$0] }
            ?? MangaTextStatistic(dateKey: day, deviceId: device.id, deviceName: device.name)
        row.charactersRead = StatisticsNumbers.adding(row.charactersRead, characters)
        row.lastModified = max(Int(Date().timeIntervalSince1970 * 1000), StatisticsNumbers.nextStamp(row.lastModified))
        // Load and sync already merge this history. A local turn advances only the owned row.
        if let current {
            let previous = textStatistics[current]
            if row.lastModified > previous.lastModified {
                textStatistics[current] = row
            } else if let merged = MangaTextStatistic.merged([previous, row]).first {
                textStatistics[current] = merged
            }
        } else {
            let key = row.key
            let insertion = textStatistics.firstIndex { $0.key > key } ?? textStatistics.endIndex
            textStatistics.insert(row, at: insertion)
        }
        sessionCharacters = StatisticsNumbers.adding(sessionCharacters, characters)
        if let root = bookRoot { try? ReadingStatisticsStore.saveText(textStatistics, root: root, origin: statisticsOrigin) }
    }

    func reloadStatistics() {
        guard let bookRoot else { return }
        statistics?.mergeHistory(ReadingStatisticsStore.reading(root: bookRoot))
        textStatistics = MangaTextStatistic.merged(textStatistics + ReadingStatisticsStore.text(root: bookRoot))
    }

    func persistStatistics() {
        statistics?.update(currentPage: pagesRead)
        saveCurrentStatistics()
    }

    private func saveCurrentStatistics() {
        guard let bookRoot else { return }
        if let rows = statistics?.statisticsForPersistence() {
            try? ReadingStatisticsStore.save(rows, root: bookRoot, origin: statisticsOrigin)
        }
    }

    // MARK: Rendering

    func renderCurrentPage(controller: MangaWebViewController, screenSize: CGSize, userConfig: UserConfig,
                           preserveViewport: Bool = false, onLoadToken: ((Int) -> Void)? = nil) {
        guard let book, !book.pages.isEmpty, screenSize.width > 0, screenSize.height > 0 else { return }
        let index = max(0, min(pageIndex, book.pages.count - 1))
        // In a spread the right/earlier page is the spread start; the later page (if any) goes left.
        let twoPage = twoPageActive
        let rightIndex = twoPage ? Self.spreadStart(index) : index
        let page = book.pages[rightIndex]
        let leftPage = (twoPage && rightIndex + 1 < book.pages.count) ? book.pages[rightIndex + 1] : nil
        // Everything the off-main render needs is captured up front as Sendable values, so the
        // build Task never reaches back into the non-Sendable `userConfig`.
        let config = renderConfig(screenSize: screenSize, userConfig: userConfig)
        var allowedPaths = Set([page.imagePath.trimmingPrefixSlash()])
        if let leftPage { allowedPaths.insert(leftPage.imagePath.trimmingPrefixSlash()) }

        let adjacentIndexes = adjacentIndexes(currentIndex: rightIndex, pageCount: book.pages.count, twoPage: twoPage)
        let imageIndexes = ([rightIndex] + adjacentIndexes).flatMap { candidate in
            twoPage && candidate + 1 < book.pages.count ? [candidate, candidate + 1] : [candidate]
        }
        for imageIndex in imageIndexes { allowedPaths.insert(book.pages[imageIndex].imagePath.trimmingPrefixSlash()) }
        let priorityIndexes = Array(imageIndexes.dropFirst(twoPage && leftPage != nil ? 2 : 1).prefix(twoPage ? 2 : 1)) + imageIndexes
        let wantedPaths = priorityIndexes.map { book.pages[$0].imagePath.trimmingPrefixSlash() }
        preloadTask?.cancel()
        cropDocument = nil
        renderGeneration += 1
        let generation = renderGeneration

        // Build (or reuse) the HTML off the main actor via the render cache, then load. On a
        // preload hit this resolves immediately; on a miss the (possibly large) build happens on
        // the actor's executor so the main thread never blocks. A newer render supersedes this one.
        Task { [renderCache, imageLoader] in
            guard self.renderGeneration == generation else { return }
            await imageLoader.setWindow(wantedPaths)
            self.startupTrace.mark("html_started")
            let html = await renderCache.htmlFor(page: page, leftPage: leftPage, config: config)
            self.startupTrace.mark("html_finished")
            guard self.renderGeneration == generation else { return }
            let loadToken = controller.load(html: html, allowedImagePaths: allowedPaths,
                preservingViewport: preserveViewport ? controller.viewportForReload() : nil)
            self.cropDocument = (index, twoPage, rightIndex..<(rightIndex + (leftPage == nil ? 1 : 2)))
            onLoadToken?(loadToken)
            self.preloadAdjacentPages(config: config, controller: controller, loadToken: loadToken, generation: generation)
        }

        scheduleBookmark(page: index)
    }

    /// HTML preparation, encoded reads and WebKit decoding are independent background work.
    /// A new render cancels its predecessor before it can enqueue more speculative images.
    private func preloadAdjacentPages(config: MangaPageRenderConfig, controller: MangaWebViewController,
                                      loadToken: Int, generation: Int) {
        guard let book, !book.pages.isEmpty else { return }
        let twoPage = twoPageActive
        let current = twoPage ? Self.spreadStart(pageIndex) : pageIndex
        let indexes = adjacentIndexes(currentIndex: current, pageCount: book.pages.count, twoPage: twoPage)
        let pages = indexes.flatMap { index -> [MokuroPage] in
            twoPage && index + 1 < book.pages.count ? [book.pages[index], book.pages[index + 1]] : [book.pages[index]]
        }
        preloadTask = Task(priority: .utility) { [renderCache, imageLoader, book] in
            async let html: Void = renderCache.preloadAdjacentPages(book: book, pageIndexes: indexes, twoPage: twoPage, config: config)
            var candidates: [MangaImageDecodeCandidate] = []
            for page in pages {
                guard !Task.isCancelled else { return }
                if let source = await imageLoader.source(relativePath: page.imagePath.trimmingPrefixSlash()) {
                    candidates.append(MangaImageDecodeCandidate(url: source.url, width: page.imageWidth, height: page.imageHeight))
                }
            }
            guard !Task.isCancelled, self.renderGeneration == generation else { return }
            controller.setPredecodeScript(MangaImagePredecode.script(pageIndex: current, candidates: candidates), for: loadToken)
            await imageLoader.prepare(pages.map { $0.imagePath.trimmingPrefixSlash() })
            _ = await html
        }
    }

    private func adjacentIndexes(currentIndex: Int, pageCount: Int, twoPage: Bool) -> [Int] {
        if !twoPage { return mangaAdjacentPreloadIndexes(currentIndex: currentIndex, pageCount: pageCount) }
        return [currentIndex + 2, currentIndex - 2, currentIndex + 4, currentIndex - 4, currentIndex + 6]
            .filter { $0 >= 0 && $0 < pageCount }
    }

    private func renderConfig(screenSize: CGSize, userConfig: UserConfig) -> MangaPageRenderConfig {
        let canTranslate = AiChatSettingsStore.shared.showsReaderTranslationControls
        return MangaPageRenderConfig(
            backgroundCssColor: "#000000",
            scanNonJapaneseText: userConfig.mangaScanNonJapaneseText,
            viewportCssWidth: Int(screenSize.width.rounded()),
            viewportCssHeight: Int(screenSize.height.rounded()),
            singleTapLookup: userConfig.mangaSingleTapLookup,
            useNotoSansJpFont: userConfig.mangaUseNotoSansJpFont,
            showActionButtons: !canTranslate || userConfig.mangaShowActionButtons,
            selectionScript: Self.selectionScript,
            showCopyButton: !canTranslate || userConfig.mangaShowCopyButton,
            showTranslationButton: canTranslate,
            pretranslationFolder: isWelcomeManga ? nil : metadata.folder,
            hideCopyForSavedTranslation: userConfig.mangaHideCopyForSavedTranslation,
            enlargeSmallText: userConfig.mangaEnlargeSmallText,
            textEnlargementAmount: userConfig.mangaTextEnlargement.amount,
            smallTextThreshold: userConfig.mangaTextEnlargement.threshold,
            showFurigana: userConfig.mangaShowFurigana,
            welcomeManga: isWelcomeManga
        )
    }

    // MARK: Navigation

    func navigate(_ direction: NavigationDirection) {
        // In a spread, a page turn moves a whole spread (±2 from the current spread's even start).
        if twoPageActive, let book, !book.pages.isEmpty {
            let start = Self.spreadStart(pageIndex)
            let target = direction == .forward ? start + 2 : start - 2
            guard target >= 0, target < book.pages.count else {
                if direction == .forward { finishOnLastSpread() }
                return
            }
            goToPage(target, isTurn: true)
            return
        }
        guard let target = MangaPageNavigation.targetIndex(
            currentIndex: pageIndex,
            pageCount: pageCount,
            direction: direction
        ) else { return }
        goToPage(target, isTurn: true)
    }

    func goToPage(_ index: Int, isTurn: Bool = false) {
        guard index != pageIndex, (0..<pageCount).contains(index) else { return }
        awaitingTutorialTurn = false
        usage?.record(.page, source: isTurn ? nil : "jump", page: index + 1, from: pageIndex + 1, to: index + 1)
        // A spread turn completes every page that was on screen, including an odd page's partner.
        let shown = twoPageActive ? Self.spreadStart(pageIndex) : pageIndex
        let completed = isTurn && index > pageIndex ? shown..<index : 0..<0
        recordTurn(completed)
        // pageChanged already advanced the clock. Counting the same turn again also
        // charges the time spent saving the old page to the new page.
        statistics?.pageChanged(currentPage: pagesRead, completedPages: completed.count)
        saveCurrentStatistics()
        // The view observes pageIndex to drive the directional page-turn slide and re-render.
        pageIndex = index
        writeBookmark(page: index, action: isTurn ? "pageTurn" : "jump")
    }

    // MARK: Image file resolution (for screenshot crop)

    func imageFile(forPageIndex index: Int) -> URL? {
        guard let book, let bookRoot, let page = book.pages.first(where: { $0.index == index }) else { return nil }
        let relative = page.imagePath.trimmingPrefixSlash()
        guard !relative.isEmpty else { return nil }
        let candidate = bookRoot.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        // Containment guard mirrors the scheme handler (incl. symlink canonicalization).
        let rootPath = bookRoot.standardizedFileURL.resolvingSymlinksInPath().path
        guard candidate.path.hasPrefix(rootPath + "/"),
              FileManager.default.fileExists(atPath: candidate.path) else {
            return nil
        }
        return candidate
    }

    // MARK: Dictionary lookup (reuses the shared engine + popup model)

    private var lookupGeneration = 0
    func handleTextSelection(_ selection: SelectionData, maxResults: Int, scanLength: Int,
                             isVertical: Bool, isFullWidth: Bool,
                             parentID: UUID? = nil,
                             highlight: ((Int, String) async -> Bool)? = nil) async -> Int? {
        guard !Task.isCancelled, presentation != .closed else { return nil }
        if let parentID {
            // A retiring dictionary WebView may still deliver a queued tap.
            guard closeChildPopups(of: parentID) else { return nil }
        } else {
            closePopups()
        }
        let generation = lookupGeneration
        // A tap in a definition belongs to the original bubble, even several cards deep.
        let block = popups.first?.currentSelection?.mangaWordContext?.id ?? selection.mangaWordContext?.id
        let lookupPage = usagePage(for: block)
        let study = await selection.mangaWordContext?.word(folder: metadata.folder, scan: selection.text)
        let candidate = study == nil
            ? await selection.mangaWordContext?.containingWord(scan: selection.text, limit: scanLength)
            : nil
        guard !Task.isCancelled, lookupGeneration == generation else { return nil }
        func lookup(_ text: String, precedingText: String, study: JapaneseTap.StudyWord? = nil) async -> LookupSnapshot {
            let ordinary = await LookupEngine.shared.lookupTapAsync(
                text, maxResults: maxResults, scanLength: scanLength, precedingText: precedingText, study: study)
            guard isWelcomeManga, selection.mangaWordContext != nil, lookupGeneration == generation,
                  let glossary = DictionaryManager.shared.welcomeGlossary else { return ordinary }
            return await WelcomeGlossary.supplement(ordinary, from: glossary, text: text,
                                                    maxResults: maxResults, scanLength: scanLength)
        }
        var snapshot = await lookup(candidate?.word ?? selection.text,
                                    precedingText: candidate == nil ? selection.precedingText : "", study: study)
        guard !Task.isCancelled, lookupGeneration == generation else { return nil }
        var prefix = ""
        if let candidate {
            if let first = snapshot.results.first, cxxStringToSwift(first.matched).utf8.elementsEqual(candidate.word.utf8) {
                prefix = candidate.prefix
            } else {
                snapshot = await lookup(selection.text, precedingText: selection.precedingText)
                guard !Task.isCancelled, lookupGeneration == generation else { return nil }
            }
        }
        let lookupResults = snapshot.results
        usage?.record(.lookup, text: lookupResults.first.map { cxxStringToSwift($0.matched) } ?? selection.text,
            term: lookupResults.first.map { cxxStringToSwift($0.term.expression) },
            source: popups.contains { $0.showPopup } ? "popup" : "page", found: !lookupResults.isEmpty, page: lookupPage)
        let dictionaryStyles = snapshot.styles
        guard let firstResult = lookupResults.first else { return nil }
        let matchedLength = cxxStringToSwift(firstResult.matched).unicodeScalars.count
        if let highlight {
            guard await highlight(matchedLength, prefix), !Task.isCancelled, lookupGeneration == generation else { return nil }
        }
        // Publish the complete card once. A pending SwiftUI dismissal could previously
        // remove a card between reading count and writing popups[count - 1].
        popups.append(PopupItem(
            showPopup: true,
            currentSelection: selection,
            lookupResults: lookupResults,
            dictionaryStyles: dictionaryStyles,
            isVertical: isVertical,
            isFullWidth: isFullWidth,
            clearSelection: false,
            sasayakiCue: nil
        ))
        return matchedLength
    }

    func closePopups() {
        lookupGeneration += 1
        // PopupView uses an identity transition. There is no exit animation to wait for.
        if !popups.isEmpty { popups.removeAll() }
    }

    @discardableResult
    func closeChildPopups(of parentID: UUID) -> Bool {
        guard let parent = popups.firstIndex(where: { $0.id == parentID }) else { return false }
        lookupGeneration += 1
        if parent + 1 < popups.count { popups = Array(popups.prefix(parent + 1)) }
        return true
    }

    func dismissPopup(_ id: UUID, in controller: MangaWebViewController) {
        guard let index = popups.firstIndex(where: { $0.id == id }) else { return }
        if index == 0 {
            clearSelection(in: controller)
            closePopups()
        } else {
            lookupGeneration += 1
            var remaining = Array(popups.prefix(index))
            remaining[index - 1].clearSelection.toggle()
            popups = remaining
        }
    }

    func clearSelection(in controller: MangaWebViewController) {
        controller.clearRevealedBubbles()
    }

    // MARK: Bookmark persistence (debounced)

    private func scheduleBookmark(page: Int) {
        // Rendering, appearance changes and opening a book do not constitute navigation.
        // goToPage commits actual turns immediately, before a render can be cancelled.
    }

    /// Cancels the in-flight adjacent-page preload, if any (e.g. on reader close). The preload is a
    /// pure cache-warming task with no user-visible state, so cancelling it just stops needless work.
    func cancelPreload() {
        preloadTask?.cancel()
        preloadTask = nil
        renderGeneration += 1
        Task { await imageLoader.cancelPreparation() }
    }

    /// Flushes any pending debounced bookmark write immediately (e.g. on reader close).
    func flushPendingBookmark() {
        bookmarkSaveTask?.cancel()
        bookmarkSaveTask = nil
        if let page = pendingBookmarkPage {
            writeBookmark(page: page)
            pendingBookmarkPage = nil
        }
    }

    func reloadAfterHttpBookmark() {
        guard let bookRoot, let book else { return }
        bookmarkSaveTask?.cancel()
        bookmarkSaveTask = nil
        pendingBookmarkPage = nil
        if let id = syncId(for: metadata) { positionSession = ReadingPositionRepository.shared.open(bookId: id, root: bookRoot) }
        guard !awaitingTutorialTurn,
              let restored = (positionSession?.initialBookmark ?? BookStorage.loadBookmark(root: bookRoot))?.chapterIndex else { return }
        let index = max(0, min(restored, max(0, book.pages.count - 1)))
        // Another device's position is not a completed page here.
        if index != pageIndex { statistics?.pageChanged(currentPage: pagesRead, completedPages: 0) }
        pageIndex = index
    }

    /// Unfolding, rotating, switching to two pages or reopening can show the last spread without a
    /// turn to it. Turning on from there is what tells that it was read.
    private func finishOnLastSpread() {
        guard let bookRoot, (BookStorage.loadBookmark(root: bookRoot)?.characterCount ?? 0) < pageCount else { return }
        writeBookmark(page: pageIndex)
    }

    private func writeBookmark(page: Int, action: String = "pageTurn") {
        guard let bookRoot, pageCount > 0 else { return }
        let total = pageCount
        // The last spread shows the last page too, so the book is finished there. It still reopens
        // at the page it was left on.
        let read = twoPageActive && Self.spreadStart(page) + 2 >= total ? total : page + 1
        let bookmark = Bookmark(
            chapterIndex: page,
            progress: Double(read) / Double(total),
            characterCount: read,
            lastModified: Date()
        )
        if let positionSession {
            guard let event = positionSession.navigate(bookmark: bookmark, action: action) else { return }
            _ = ReadingPositionRepository.shared.record(root: bookRoot, event: event)
        } else {
            try? BookStorage.save(bookmark, inside: bookRoot, as: FileNames.bookmark)
        }
        // Fire-and-forget push to the HTTP KV sync server (no-op unless sync is enabled).
        HttpSyncManager.shared.onPageTurnPersisted(book: metadata)
    }

    // MARK: Selection script

    private static let selectionScript: String = {
        guard let url = Bundle.main.url(forResource: "selection", withExtension: "js"),
              let js = try? String(contentsOf: url, encoding: .utf8) else {
            return ""
        }
        return js
    }()
}

extension String {
    func trimmingPrefixSlash() -> String {
        var s = self
        while s.hasPrefix("/") { s.removeFirst() }
        return s
    }
}

/// The statistics sheet passes counts and normalized book identities to Core, never OCR text.
nonisolated struct MangaForecast: Sendable {
    struct PriorBook: Sendable, Equatable {
        let pages: Int
        let characters: Int
        let readingSeconds: Double
        var syncId: String?
    }

    let pageCharacters: [Int]
    let priorBooks: [PriorBook]

    @concurrent static func load(current: BookMetadata, pages: [MokuroPage], cached: [Int]?, directory: URL) async -> Self {
        let counts = cached ?? pages.map(\.ocrCharacterCount)
        let snapshot = await StatisticsOverview.librarySnapshot(in: directory)
        return Self(pageCharacters: counts, priorBooks: history(snapshot.books, excluding: current))
    }

    static func history(_ books: [BookReadingSummary], excluding current: BookMetadata) -> [PriorBook] {
        // Cloud-only summaries use the hashed sync ID until the volume is installed locally.
        func key(_ book: BookMetadata) -> String {
            guard let id = syncId(for: book) else { return book.id.uuidString }
            return id.hasPrefix("icloud:") ? id : "icloud:" + ICloudStatisticsDay.bookKey(id)
        }
        var ids: Set = [current.id]
        let currentKey = key(current)
        return books.compactMap { summary in
            guard summary.isManga, summary.pages > 0, summary.characters > 0,
                  summary.seconds.isFinite, summary.seconds > 0, !ids.contains(summary.id) else { return nil }
            let identity = key(summary.book)
            guard identity != currentKey else { return nil }
            ids.insert(summary.id)
            // Core checks eligibility before deduplicating, so a partial copy cannot hide a usable one.
            return PriorBook(pages: summary.pages, characters: summary.characters, readingSeconds: summary.seconds,
                             syncId: identity)
        }
    }
}
