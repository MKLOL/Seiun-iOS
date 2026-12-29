//
//  ReaderViewModel.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  Copyright © 2026 ッツ Reader Authors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import EPUBKit
import SwiftUI
import CHoshiDicts

enum ActiveSheet: Identifiable {
    case appearance
    case chapters
    case highlights
    case statistics
    case sasayaki
    var id: Self { self }
}

struct PopupItem: Identifiable {
    let id: UUID = UUID()
    var showPopup: Bool
    var currentSelection: SelectionData?
    var lookupResults: [LookupResult] = []
    var dictionaryStyles: [String: String] = [:]
    var isVertical: Bool
    var isFullWidth: Bool
    var clearSelection: Bool
    var sasayakiCue: SasayakiMatch?
}

extension Array where Element == PopupItem {
    // WebKit can deliver a nested tap after its card was dismissed or replaced.
    func visiblePopupIndex(_ id: UUID) -> Int? {
        firstIndex { $0.id == id && $0.showPopup }
    }
}

private struct Position {
    var index: Int
    var progress: Double
}

@Observable
@MainActor
class ReaderLoaderViewModel {
    var document: EPUBDocument?
    private(set) var readerModel: ReaderViewModel?
    let book: BookMetadata
    private(set) var reservedSyncId: String?
    /// The book's files are missing or cannot be parsed; the loader offers a way back.
    private(set) var loadFailed = false
    private var didAttemptLoad = false
    private let usageLog: UsageLog
    
    var rootURL: URL? {
        guard let booksFolder = try? BookStorage.getBooksDirectory(),
              let folder = book.folder else {
            return nil
        }
        return booksFolder.appendingPathComponent(folder)
    }
    
    init(book: BookMetadata, usageLog: UsageLog = .shared) {
        self.book = book
        self.usageLog = usageLog
    }
    
    func loadBook(userConfig: UserConfig) async {
        guard !didAttemptLoad else { return }
        didAttemptLoad = true
        reservedSyncId = syncId(for: book)
        HttpSyncActiveBooks.open(reservedSyncId)
        // Keep the loading view non-interactive until map/legacy bookmark migration has applied.
        // ReaderViewModel must never capture a stale sidecar and then timestamp it as a new turn.
        await HttpSyncManager.shared.syncBookmarksBeforeReading(book: book)
        guard !Task.isCancelled else { return }
        guard let root = rootURL, let doc = try? BookStorage.loadEpub(root) else {
            loadFailed = true
            return
        }
        
        var bookCopy = self.book
        bookCopy.lastAccess = Date()
        try? BookStorage.save(bookCopy, inside: root, as: FileNames.metadata)
        
        let reader = ReaderViewModel(book: book, document: doc, rootURL: root,
            enableStatistics: userConfig.enableStatistics,
            autostartStatistics: userConfig.statisticsAutostartMode == .on,
            showSentenceTranslations: userConfig.readerShowSentenceTranslations,
            statisticsAutostartMode: userConfig.statisticsAutostartMode, usageLog: usageLog)
        guard reader.currentChapterURL != nil else {
            loadFailed = true
            return
        }
        readerModel = reader
        self.document = doc
    }
}

@Observable
@MainActor
class ReaderViewModel {
    let book: BookMetadata
    let document: EPUBDocument
    let rootURL: URL
    var index: Int = 0
    var currentProgress: Double = 0.0
    private(set) var sentenceModeActive = false
    private var sentenceCharacter: Int?
    private var positionSession: ReadingPositionSession?
    private var pendingPageTurn = false
    var activeSheet: ActiveSheet?
    var isLoading = true
    var bookInfo: BookInfo
    let bridge = WebViewBridge()
    
    // lookups
    private(set) var popups: [PopupItem] = []
    
    // stats
    var isTracking = false
    var isPaused = false { didSet { usage?.reading(isTracking && !isPaused) } }
    private(set) var usage: ReaderUsageSession?
    private var lastUsagePosition: String?
    private var usageJumpPending = false
    var lastTimestamp: Date = .now
    var lastCount: Int = 0
    private var readingTracker: MangaStatisticsTracker?
    private var statisticsTask: Task<Void, Never>?
    private var didLoadOnOpen = false
    private var hasStarted = false
    private var hasFinished = false
    private let usageLog: UsageLog
    let statisticsOrigin = UUID()
    var sessionStatistics: Statistics { readingTracker?.session ?? Self.getDefaultStatistic(title: document.title ?? "") }
    var todaysStatistics: Statistics { readingTracker?.today ?? Self.getDefaultStatistic(title: document.title ?? "") }
    var allTimeStatistics: Statistics { readingTracker?.allTime ?? Self.getDefaultStatistic(title: document.title ?? "") }
    let enableStatistics: Bool
    let autostartStatistics: Bool
    let statisticsAutostartMode: StatisticsAutostartMode
    
    // sasayaki
    var sasayakiPlayer: SasayakiPlayer!
    var wasPaused = false
    
    /// Reader setting: show a translate button after each pre-translated sentence.
    var showSentenceTranslations: Bool
    
    // highlights
    var highlights: [Highlight] = []
    
    // navigation history
    private var backHistory: [Position] = []
    private var forwardHistory: [Position] = []
    /// Whether the header has a line for the ways back and forth. It keeps the line until another
    /// chapter opens: taking it away with the last of them gave the page a new size in the middle
    /// of a page turn, which was then lost.
    private(set) var hasHistoryLine = false
    private var currentPosition: Position { Position(index: index, progress: currentProgress) }
    var backTarget: Int? { backHistory.last.map { calculateCharacterProgress(for: $0) } }
    var forwardTarget: Int? { forwardHistory.last.map { calculateCharacterProgress(for: $0) } }
    
    init(
        book: BookMetadata,
        document: EPUBDocument,
        rootURL: URL,
        enableStatistics: Bool,
        autostartStatistics: Bool,
        showSentenceTranslations: Bool,
        statisticsAutostartMode: StatisticsAutostartMode? = nil,
        usageLog: UsageLog = .shared
    ) {
        self.book = book
        self.document = document
        self.rootURL = rootURL
        self.enableStatistics = enableStatistics
        self.autostartStatistics = autostartStatistics
        self.statisticsAutostartMode = statisticsAutostartMode ?? (autostartStatistics ? .on : .off)
        self.showSentenceTranslations = showSentenceTranslations
        self.usageLog = usageLog
        
        // A synced bookmark may describe a different edition. A fallback is local
        // presentation state, never a navigation event in the shared journal.
        if let bookmark = BookStorage.loadBookmark(root: rootURL),
           Self.chapterURL(in: document, at: bookmark.chapterIndex) != nil {
            index = bookmark.chapterIndex
            currentProgress = Self.restoredProgress(bookmark.progress)
        } else {
            index = document.spine.items.indices.first { Self.chapterURL(in: document, at: $0) != nil } ?? 0
        }

        if let b = BookStorage.loadBookInfo(root: rootURL) {
            bookInfo = b
        } else {
            bookInfo = BookInfo(characterCount: 0, chapterInfo: [:])
        }
        
        sasayakiPlayer = SasayakiPlayer(
            rootURL: rootURL,
            bridge: bridge,
            loadChapter: { [weak self] chapterIndex, progress in
                self?.flushStats()
                self?.loadChapter(index: chapterIndex, progress: progress)
                self?.resetTrackingBaseline()
            },
            getCurrentIndex: { [weak self] in
                self?.index ?? 0
            }
        )
    }

    /// Construction can happen while SwiftUI evaluates a parent. Reader effects begin only
    /// when the retained model is actually presented, and never repeat after a redraw.
    func start() {
        guard !hasStarted, !hasFinished else { return }
        hasStarted = true
        usage = ReaderUsageSession(book: book, log: usageLog)
        if enableStatistics { loadStatistics() }
        if enableStatistics, autostartStatistics { startTracking() }
        highlights = BookStorage.loadHighlights(root: rootURL) ?? []

        if let id = syncId(for: book) {
            positionSession = ReadingPositionRepository.shared.open(bookId: id, root: rootURL)
            if let restored = positionSession?.initialBookmark,
               Self.chapterURL(in: document, at: restored.chapterIndex) != nil {
                index = restored.chapterIndex
                currentProgress = Self.restoredProgress(restored.progress)
            }
            resetTrackingBaseline()
        }
        preloadSentenceTranslationsAndReloadIfNeeded()
    }
    
    @discardableResult
    func finish() -> Bool {
        guard !hasFinished else { return false }
        hasFinished = true
        closePopups()
        persistReadingTime()
        stopTracking()
        usage?.close()
        sasayakiPlayer.teardown()
        return true
    }

    var currentChapterCount: Int {
        guard document.spine.items.indices.contains(index),
              let manifestItem = document.manifest.items[document.spine.items[index].idref],
              let chapterInfo = bookInfo.chapterInfo[manifestItem.path] else {
            return 0
        }
        return chapterInfo.currentTotal + chapterInfo.chapterCount
    }
    
    var currentCharacter: Int {
        if sentenceModeActive, let sentenceCharacter { return sentenceCharacter }
        guard document.spine.items.indices.contains(index),
              let manifestItem = document.manifest.items[document.spine.items[index].idref],
              let chapterInfo = bookInfo.chapterInfo[manifestItem.path] else {
            return 0
        }
        
        return Self.characterPosition(in: chapterInfo, progress: currentProgress)
    }

    private static func characterPosition(in chapter: BookInfo.ChapterInfo, progress: Double) -> Int {
        let fraction = restoredProgress(progress)
        // At the endpoint use the original integer. Double(Int.max) rounds up
        // to 2^63. The loaded chapter range is already bounded by the book.
        let offset = fraction == 1 ? chapter.chapterCount : Int(Double(chapter.chapterCount) * fraction)
        return chapter.currentTotal + min(offset, chapter.chapterCount)
    }

    var coverURL: URL? {
        if let book = BookStorage.loadMetadata(root: rootURL) {
            return book.coverURL
        }
        return nil
    }
    
    private static func restoredProgress(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    private static func chapterURL(in document: EPUBDocument, at index: Int) -> URL? {
        guard document.spine.items.indices.contains(index),
              let item = document.manifest.items[document.spine.items[index].idref],
              let url = document.resourceURL(for: item.path),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return url
    }

    fileprivate var currentChapterURL: URL? {
        Self.chapterURL(in: document, at: index)
    }

    private var chapterRange: (start: Int, end: Int)? {
        guard document.spine.items.indices.contains(index),
              let manifestItem = document.manifest.items[document.spine.items[index].idref],
              let info = bookInfo.chapterInfo[manifestItem.path] else {
            return nil
        }
        return (info.currentTotal, info.currentTotal + info.chapterCount)
    }
    
    func handleRestoreCompleted() {
        if usageJumpPending {
            let position = "\(index):\(currentCharacter)"
            if lastUsagePosition != position { usage?.record(.page, source: "jump", chapter: index + 1, character: currentCharacter) }
            lastUsagePosition = position
            usageJumpPending = false
        }
        if !sasayakiPlayer.hasAudio {
            sasayakiPlayer.restoreAudio()
        }
        isLoading = false
        sasayakiPlayer.handleRestoreCompleted(currentIndex: index)
    }
    
    func importSasayakiAudio(from url: URL) throws {
        try sasayakiPlayer.importAudio(from: url)
    }
    
    func loadOnOpen() {
        guard !didLoadOnOpen, !hasFinished else { return }
        didLoadOnOpen = true
        loadCurrentChapter()
        resetTrackingBaseline()
    }
    
    /// Audio playing in the normal reader drives this device's position, as on Android. Sentence
    /// mode suspends its cues, so there the reader follows other devices as usual.
    var audiobookDrivesPosition: Bool { sasayakiPlayer.isPlaying && !sentenceModeActive }

    func syncAfterForeground() async {
        guard !audiobookDrivesPosition else { return }
        await HttpSyncManager.shared.syncBookmarksBeforeReading(book: book)
        // Playback can start from the lock screen while the bookmarks are pulled.
        guard !audiobookDrivesPosition else { return }
        reloadAfterHttpBookmark()
    }
    
    func flushAutoSync() async {
        async let statistics: Void = HttpStatisticsLane.shared.refresh()
        await HttpSyncManager.shared.flushBookmarkSync()
        await statistics
    }
    
    func updateProgress(_ progress: Double) {
        guard !sentenceModeActive else { return }
        currentProgress = progress
        bridge.updateProgress(progress)
    }
    
    func saveBookmark(progress: Double) {
        guard !sentenceModeActive else { return }
        persistBookmark(progress: progress, captureNavigation: pendingPageTurn)
        pendingPageTurn = false
        let position = "\(index):\(currentCharacter)"
        if let previous = lastUsagePosition, previous != position {
            usage?.record(.page, source: usageJumpPending ? "jump" : nil, chapter: index + 1, character: currentCharacter)
        }
        // What a jump skipped was not read.
        if usageJumpPending { resetTrackingBaseline() }
        usageJumpPending = false
        lastUsagePosition = position
        flushStats()
    }

    func beginPageTurn() { pendingPageTurn = true }
    
    func beginSentenceMode() {
        flushStats()
        closePopups()
        sentenceModeActive = true
        sasayakiPlayer.visualUpdatesSuspended = true
        sentenceCharacter = nil
    }

    func sentenceProgress(for sentenceBook: SentenceBook) -> SentenceReadingProgress {
        var metrics: [Int: SentenceChapterMetric] = [:]
        for (index, item) in document.spine.items.enumerated() {
            guard let path = document.manifest.items[item.idref]?.path,
                  let info = bookInfo.chapterInfo[path] else { continue }
            metrics[index] = SentenceChapterMetric(start: info.currentTotal, count: info.chapterCount)
        }
        return SentenceReadingProgress(book: sentenceBook, metrics: metrics, characterCount: bookInfo.characterCount)
    }

    /// Opening/restoring a sentence changes the statistics baseline, without publishing a
    /// navigation or crediting the jump from an ordinary page's position inside that sentence.
    func prepareSentenceProgress(_ point: SentenceProgressPoint) {
        guard sentenceModeActive else { return }
        flushStats()
        sentenceCharacter = point.characterCount
        resetTrackingBaseline()
    }

    /// Keep sentence turns on the same durable bookmark, statistics and sync path as page turns.
    func saveSentenceProgress(_ point: SentenceProgressPoint) {
        guard sentenceModeActive else { return }
        index = point.chapterIndex
        sentenceCharacter = point.characterCount
        persistBookmark(progress: point.progress, action: point.progress >= 1 ? "finishBook" : "sentenceTurn")
        usage?.record(.page, source: "sentence", chapter: index + 1, character: currentCharacter)
        lastUsagePosition = "\(index):\(currentCharacter)"
        if enableStatistics, !isTracking, statisticsAutostartMode == .pageturn { startTracking() }
        flushStats()
    }

    func endSentenceMode() {
        flushStats()
        sentenceModeActive = false
        sasayakiPlayer.visualUpdatesSuspended = false
        sentenceCharacter = nil
        resetTrackingBaseline()
        loadCurrentChapter()
    }

    func jumpToCharacter(_ characterCount: Int) {
        guard let result = bookInfo.resolveCharacterPosition(characterCount),
              recordPositionBeforeJump(to: result.spineIndex) else { return }
        navigate(to: Position(index: result.spineIndex, progress: result.progress))
    }
    
    func jumpToChapter(index: Int, fragment: String? = nil) {
        guard recordPositionBeforeJump(to: index) else { return }
        navigate(to: Position(index: index, progress: 0), fragment: fragment)
    }
    
    func jumpToLink(_ url: URL) -> Bool {
        guard let destination = resolveSpineDestination(for: url),
              recordPositionBeforeJump(to: destination.spineIndex) else {
            return false
        }
        
        usageJumpPending = true
        flushStats()
        
        if destination.spineIndex == self.index {
            if let fragment = destination.fragment {
                bridge.jump(to: fragment)
            } else {
                persistBookmark(progress: 0)
                bridge.send(.restoreProgress(0))
                resetTrackingBaseline()
            }
            return true
        }
        
        loadChapter(index: destination.spineIndex, progress: 0, fragment: destination.fragment)
        resetTrackingBaseline()
        return true
    }
    
    func syncProgressAfterLinkJump(_ progress: Double) {
        flushStats() // the time spent before the jump
        usageJumpPending = true
        pendingPageTurn = true
        saveBookmark(progress: progress)
    }
    
    func nextChapter() -> Bool {
        guard index < document.spine.items.count - 1 else { return false }
        for candidate in (index + 1)..<document.spine.items.count {
            if loadChapter(index: candidate, progress: 0) {
                flushStats()
                return true
            }
        }
        return false
    }
    
    func previousChapter() -> Bool {
        guard index > 0 else { return false }
        for candidate in (0..<index).reversed() {
            if loadChapter(index: candidate, progress: 1) {
                flushStats()
                return true
            }
        }
        return false
    }
    
    private var lookupGeneration = 0
    private(set) var isLookingUp = false
    func handleTextSelection(_ selection: SelectionData, maxResults: Int, scanLength: Int, isVertical: Bool, isFullWidth: Bool,
                             autoPause: Bool, parentID: UUID? = nil) async -> Int? {
        guard !Task.isCancelled, !hasFinished, !sentenceModeActive else { return nil }
        if let parentID {
            guard let parent = popups.visiblePopupIndex(parentID) else { return nil }
            popups = Array(popups.prefix(parent + 1))
        } else {
            // Replacing the root must not restart an audiobook between taps.
            popups.removeAll()
        }
        lookupGeneration += 1
        let generation = lookupGeneration
        isLookingUp = true
        defer {
            if lookupGeneration == generation {
                isLookingUp = false
                if popups.isEmpty { resumeAfterLookup() }
            }
        }
        if autoPause, sasayakiPlayer.isPlaying { sasayakiPlayer.togglePlayback(); wasPaused = true }
        let snapshot = await LookupEngine.shared.lookupTapAsync(
            selection.text, maxResults: maxResults, scanLength: scanLength, precedingText: selection.precedingText
        )
        guard !Task.isCancelled, lookupGeneration == generation else { return nil }
        let lookupResults = snapshot.results
        usage?.record(.lookup, text: lookupResults.first.map { cxxStringToSwift($0.matched) } ?? selection.text,
            term: lookupResults.first.map { cxxStringToSwift($0.term.expression) },
            source: popups.contains { $0.showPopup } ? "popup" : "page", found: !lookupResults.isEmpty, chapter: index + 1, character: currentCharacter)
        let dictionaryStyles = snapshot.styles
        var cue: SasayakiMatch? = nil
        if sasayakiPlayer.hasAudio, let offset = selection.normalizedOffset {
            cue = sasayakiPlayer.findCue(chapterIndex: index, offset: offset)
        }
        guard let firstResult = lookupResults.first else { return nil }
        popups.append(PopupItem(
            showPopup: true,
            currentSelection: selection,
            lookupResults: lookupResults,
            dictionaryStyles: dictionaryStyles,
            isVertical: isVertical,
            isFullWidth: isFullWidth,
            clearSelection: false,
            sasayakiCue: cue
        ))
        return cxxStringToSwift(firstResult.matched).unicodeScalars.count
    }

    private func resumeAfterLookup() {
        guard wasPaused else { return }
        wasPaused = false
        if !hasFinished && !sasayakiPlayer.isPlaying { sasayakiPlayer.togglePlayback() }
    }

    func closePopups() {
        lookupGeneration += 1
        isLookingUp = false
        popups.removeAll()
        resumeAfterLookup()
    }

    func closeChildPopups(of id: UUID, clearSelection: Bool = false) {
        guard let parent = popups.visiblePopupIndex(id) else { return }
        lookupGeneration += 1
        isLookingUp = false
        var kept = Array(popups.prefix(parent + 1))
        if clearSelection { kept[parent].clearSelection.toggle() }
        popups = kept
    }

    func dismissPopup(_ id: UUID) {
        guard let index = popups.visiblePopupIndex(id) else { return }
        if index == 0 {
            clearSelection()
            closePopups()
        } else {
            closeChildPopups(of: popups[index - 1].id, clearSelection: true)
        }
    }

    func clearSelection() {
        bridge.send(.clearSelection)
    }
    
    func startTracking() {
        guard enableStatistics, !hasFinished, !isTracking else { return }
        isTracking = true
        isPaused = UIApplication.shared.applicationState != .active
        usage?.reading(!isPaused)
        lastTimestamp = .now
        lastCount = currentCharacter
        readingTracker?.start(currentPage: currentCharacter)
        // The session outlives ReaderView's visibility while sentence mode covers it.
        statisticsTask?.cancel()
        statisticsTask = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
                guard let self else { return }
                self.updateStats()
                ticks += 1
                if ticks % 10 == 0 { self.saveStats() }
            }
        }
    }
    
    func stopTracking() {
        guard isTracking else { return }
        flushStats()
        // A reader window can close while inactive; pause must not accrue that background gap.
        let stoppedAt = Date.now
        if isPaused { readingTracker?.resetBaseline(currentPage: currentCharacter, now: stoppedAt) }
        readingTracker?.pause(currentPage: currentCharacter, now: stoppedAt)
        usage?.reading(false)
        isTracking = false
        statisticsTask?.cancel()
        statisticsTask = nil
    }
    
    // https://github.com/ttu-ttu/ebook-reader/blob/2703b50ec52b2e4f70afcab725c0f47dd8a66bf4/apps/web/src/lib/components/book-reader/book-reading-tracker/book-reading-tracker.svelte#L72
    func updateStats() {
        guard isTracking, !isPaused else { return }
        readingTracker?.update(currentPage: currentCharacter)
    }

    func resetTrackingBaseline() {
        readingTracker?.resetBaseline(currentPage: currentCharacter)
        lastCount = currentCharacter
        lastTimestamp = .now
    }
    
    func addHighlight(_ color: HighlightColor, _ creation: HighlightData) {
        guard let range = chapterRange else { return }
        let highlight = Highlight(
            id: creation.id,
            character: range.start + creation.start,
            offset: creation.offset,
            text: creation.text,
            color: color,
            createdAt: Date()
        )
        highlights.append(highlight)
        saveHighlights()
        syncHighlights()
    }
    
    func removeHighlight(_ highlight: Highlight) {
        highlights.removeAll { $0.id == highlight.id }
        saveHighlights()
        syncHighlights()
        if let range = chapterRange,
           highlight.character >= range.start,
           highlight.character < range.end {
            bridge.send(.removeHighlight(highlight.id.uuidString))
        }
    }
    
    func navigateBackwards() {
        guard let target = backHistory.last, Self.chapterURL(in: document, at: target.index) != nil else { return }
        backHistory.removeLast()
        forwardHistory.append(currentPosition)
        navigate(to: target)
    }
    
    func navigateForwards() {
        guard let target = forwardHistory.last, Self.chapterURL(in: document, at: target.index) != nil else { return }
        forwardHistory.removeLast()
        backHistory.append(currentPosition)
        navigate(to: target)
    }
    
    func clearForwardHistory() {
        if backHistory.isEmpty {
            forwardHistory.removeAll()
        }
    }
    
    private func navigate(to position: Position, fragment: String? = nil) {
        usageJumpPending = true
        flushStats()
        if position.index == index && fragment == nil {
            persistBookmark(progress: position.progress)
            bridge.send(.restoreProgress(position.progress))
        } else {
            loadChapter(index: position.index, progress: position.progress, fragment: fragment)
        }
        resetTrackingBaseline()
    }
    
    private func persistBookmark(progress: Double, captureNavigation: Bool = true, action: String = "pageTurn") {
        currentProgress = progress
        bridge.updateProgress(progress)
        guard captureNavigation else { return }
        let bookmark = Bookmark(
            chapterIndex: index,
            progress: progress,
            characterCount: currentCharacter,
            lastModified: Date()
        )
        if let positionSession {
            guard let event = positionSession.navigate(bookmark: bookmark, action: action) else { return }
            _ = ReadingPositionRepository.shared.record(root: rootURL, event: event)
        } else {
            try? BookStorage.save(bookmark, inside: rootURL, as: FileNames.bookmark)
        }
        HttpSyncManager.shared.onPageTurnPersisted(book: book)
    }

    @discardableResult
    private func loadChapter(index: Int, progress: Double, fragment: String? = nil) -> Bool {
        guard let url = Self.chapterURL(in: document, at: index) else { return false }
        // Audiobook auto-scroll can cross a chapter boundary without a page-turn gesture.
        // The previous chapter's selections and audio offsets no longer apply.
        if self.index != index { closePopups() }
        isLoading = true
        sasayakiPlayer.prepareTransition()
        self.index = index
        hasHistoryLine = !backHistory.isEmpty || !forwardHistory.isEmpty
        persistBookmark(progress: progress)
        pendingPageTurn = false
        let cues = sasayakiPlayer.hasMatch ? sasayakiPlayer.cues(for: index) : nil
        let highlights = chapterHighlights()
        let anchors = chapterSentenceAnchors()
        bridge.updateState(url: url, progress: progress, fragment: fragment, sasayakiCues: cues, highlights: highlights, sentenceAnchors: anchors)
        bridge.send(.loadChapter(url: url, progress: progress, fragment: fragment, sasayakiCues: cues, highlights: highlights, sentenceAnchors: anchors))
        return true
    }

    private func loadCurrentChapter() {
        if let url = currentChapterURL {
            let cues = sasayakiPlayer.hasMatch ? sasayakiPlayer.cues(for: index) : nil
            let highlights = chapterHighlights()
            let anchors = chapterSentenceAnchors()
            bridge.updateState(url: url, progress: currentProgress, sasayakiCues: cues, highlights: highlights, sentenceAnchors: anchors)
            bridge.send(.loadChapter(url: url, progress: currentProgress, fragment: nil, sasayakiCues: cues, highlights: highlights, sentenceAnchors: anchors))
        }
    }
    
    func reloadAfterHttpBookmark() {
        if let id = syncId(for: book) { positionSession = ReadingPositionRepository.shared.open(bookId: id, root: rootURL) }
        guard let bookmark = positionSession?.initialBookmark ?? BookStorage.loadBookmark(root: rootURL),
              Self.chapterURL(in: document, at: bookmark.chapterIndex) != nil else { return }
        // Already showing this place: reloading would only drop the popup and selection.
        let progress = Self.restoredProgress(bookmark.progress)
        guard bookmark.chapterIndex != index || progress != currentProgress else { return }
        index = bookmark.chapterIndex
        currentProgress = progress
        sentenceCharacter = nil
        // A lookup left open would point at text this jump replaces.
        closePopups()
        if !sentenceModeActive { loadCurrentChapter() }
        resetTrackingBaseline()
    }

    isolated deinit {
        statisticsTask?.cancel()
        usage?.close()
    }
    
    private func resolveSpineDestination(for url: URL) -> (spineIndex: Int, fragment: String?)? {
        let targetPath = normalizedFilePath(url)
        
        for (spineIndex, spineItem) in document.spine.items.enumerated() {
            guard let manifestItem = document.manifest.items[spineItem.idref] else {
                continue
            }
            guard let chapterURL = document.resourceURL(for: manifestItem.path) else { continue }
            let chapterPath = normalizedFilePath(chapterURL)
            if chapterPath == targetPath {
                return (spineIndex, normalizeFragment(url.fragment))
            }
        }
        
        return nil
    }
    
    private func normalizedFilePath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
    
    private func normalizeFragment(_ fragment: String?) -> String? {
        guard let fragment, !fragment.isEmpty else {
            return nil
        }
        return fragment.removingPercentEncoding ?? fragment
    }
    
    private func flushStats() {
        guard isTracking, !isPaused else { return }
        updateStats()
        saveStats()
    }
    
    // https://github.com/ttu-ttu/ebook-reader/blob/2703b50ec52b2e4f70afcab725c0f47dd8a66bf4/apps/web/src/lib/components/book-reader/book-reading-tracker/book-reading-tracker.svelte#L722
    private func saveStats() {
        if let rows = readingTracker?.statisticsForPersistence() {
            try? ReadingStatisticsStore.save(rows, root: rootURL, origin: statisticsOrigin)
        }
    }

    private func loadStatistics() {
        // Flush the live session before replacing the tracker after a sync.
        if readingTracker != nil { flushStats() }
        readingTracker = MangaStatisticsTracker(title: document.title ?? "", initialStatistics: ReadingStatisticsStore.reading(root: rootURL), enabled: true, device: .current)
        if isTracking { readingTracker?.start(currentPage: currentCharacter) }
    }

    func reloadStatistics() {
        readingTracker?.mergeHistory(ReadingStatisticsStore.reading(root: rootURL))
    }

    func persistReadingTime() {
        flushStats()
        HttpReadingStatisticsSync.shared.schedule(root: rootURL, delay: .milliseconds(1500))
    }

    /// The current chapter's pre-translated sentences, as JSON for `hoshiTranslations.apply`.
    ///
    /// `nil` when the book has no blob, when the reader setting is off, or when this chapter has
    /// no translated sentences — all of which mean "place no buttons".
    private func chapterSentenceAnchors() -> String? {
        guard showSentenceTranslations,
              let folder = book.folder,
              let bookSyncId = syncId(for: book) else { return nil }
        let anchors = EpubTranslationStore.shared.anchors(
            folder: folder,
            expectedSyncId: bookSyncId,
            spineCount: document.spine.items.count,
            spine: index
        )
        guard !anchors.isEmpty else { return nil }
        guard let data = try? JSONEncoder().encode(anchors),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json
    }

    /// Resolves a pressed button to its cached translation. Nil when the blob changed underneath
    /// the rendered page (the reader then does nothing rather than guessing).
    func sentenceTranslation(id: String) -> SentenceTranslation? {
        guard showSentenceTranslations,
              let folder = book.folder,
              let bookSyncId = syncId(for: book) else { return nil }
        return EpubTranslationStore.shared.lookup(
            id: id,
            folder: folder,
            expectedSyncId: bookSyncId,
            spineCount: document.spine.items.count
        )
    }

    /// Applies the appearance toggle to the already-open reader. Reloading at the current progress
    /// also tears down existing buttons immediately when disabled.
    func setSentenceTranslationsEnabled(_ enabled: Bool) {
        guard showSentenceTranslations != enabled else { return }
        showSentenceTranslations = enabled
        if enabled {
            preloadSentenceTranslationsAndReloadIfNeeded()
        } else {
            loadCurrentChapter()
        }
    }

    func refreshSentenceTranslations(folder: String) {
        guard folder == book.folder, !hasFinished, !sentenceModeActive else { return }
        preloadSentenceTranslationsAndReloadIfNeeded()
    }

    private func preloadSentenceTranslationsAndReloadIfNeeded() {
        guard showSentenceTranslations,
              let folder = book.folder,
              let bookSyncId = syncId(for: book) else { return }
        let spineCount = document.spine.items.count
        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                EpubTranslationStore.shared.preload(
                    folder: folder,
                    expectedSyncId: bookSyncId,
                    spineCount: spineCount
                )
            }.value
            guard loaded, let self, !self.hasFinished, !self.sentenceModeActive, self.showSentenceTranslations else { return }
            // A lookup left open would point at text this reload replaces.
            self.closePopups()
            self.loadCurrentChapter()
        }
    }

    private func chapterHighlights() -> String? {
        guard let range = chapterRange else { return nil }
        let list = highlights.filter { $0.character >= range.start && $0.character < range.end }
        if list.isEmpty {
            return nil
        }
        guard let data = try? JSONEncoder().encode(list),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json
    }
    
    private func saveHighlights() {
        try? BookStorage.save(highlights, inside: rootURL, as: FileNames.highlights)
    }
    
    private func syncHighlights() {
        bridge.updateHighlights(chapterHighlights())
    }
    
    private func recordPositionBeforeJump(to chapter: Int) -> Bool {
        // The spine and table of contents can both refer to missing chapter files.
        guard Self.chapterURL(in: document, at: chapter) != nil else { return false }
        backHistory.append(currentPosition)
        forwardHistory.removeAll()
        hasHistoryLine = true
        return true
    }
    
    private func calculateCharacterProgress(for position: Position) -> Int {
        // A Position can be stale (e.g. a bookmark synced from a different EPUB build) or reference
        // a chapter whose info isn't populated yet; degrade to 0 instead of trapping.
        guard document.spine.items.indices.contains(position.index) else { return 0 }
        let spineItem = document.spine.items[position.index]
        guard let manifestItem = document.manifest.items[spineItem.idref],
              let chapterInfo = bookInfo.chapterInfo[manifestItem.path] else { return 0 }
        return Self.characterPosition(in: chapterInfo, progress: position.progress)
    }
    
    private static func getDefaultStatistic(title: String) -> Statistics {
        return Statistics(title: title, dateKey: Self.formattedDate(date: .now), charactersRead: 0, readingTime: 0, minReadingSpeed: 0, altMinReadingSpeed: 0, lastReadingSpeed: 0, maxReadingSpeed: 0, lastStatisticModified: 0)
    }
    
    private static func deduplicateStatistics(_ statistics: [Statistics]) -> [Statistics] {
        var grouped: [String: Statistics] = [:]
        for statistic in statistics {
            if let existing = grouped[statistic.dateKey] {
                if statistic.lastStatisticModified > existing.lastStatisticModified {
                    grouped[statistic.dateKey] = statistic
                }
            } else {
                grouped[statistic.dateKey] = statistic
            }
        }
        return Array(grouped.values)
    }
    
    private static func formattedDate(date: Date) -> String {
        MangaStatisticsTracker.dateKey(for: date)
    }
}
