//
//  BookshelfViewModel.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import EPUBKit

nonisolated enum BookshelfActionError: LocalizedError {
    case epubRequired
    case missingTitle
    case alreadyInLibrary
    case bookChanged

    var errorDescription: String? {
        switch self {
        case .epubRequired: "This action is available for EPUB books only."
        case .alreadyInLibrary: "A book with this title is already in your library."
        case .missingTitle: "The EPUB has no title and could not be imported."
        case .bookChanged: "The book changed. Check your library and try again."
        }
    }
}

@Observable
@MainActor
class BookshelfViewModel {
    var books: [BookMetadata] = []
    var shelves: [BookShelf] = []
    var isImporting: Bool = false
    var isImportingEpub: Bool = false
    var shouldShowError: Bool = false
    var errorMessage: String = ""
    var shouldShowSuccess: Bool = false
    var successMessage: String = ""
    var isDownloading: Bool = false
    var importBooksProgress: String?
    
    private var bookProgress: [UUID: Double] = [:]
    /// "p. X / Y" page labels for mokuro books, keyed by book id. EPUB books are absent.
    private var bookPageLabel: [UUID: String] = [:]
    private(set) var pretranslatedBookIds: Set<UUID> = []
    private var translationsTask: Task<Void, Never>?
    @ObservationIgnored private let mangaImporter: MokuroImportWorker
    @ObservationIgnored private var mangaImportTask: Task<Void, Never>?
    @ObservationIgnored private var pendingMangaImports: [URL] = []
    @ObservationIgnored private var activeMangaTask: Task<BookMetadata, Error>?
    @ObservationIgnored private var ocrChoice: CheckedContinuation<MangaOCR.Mode, Error>?
    private(set) var pendingOCRConfirmation: URL?
    private(set) var isRecognizingManga = false
    @ObservationIgnored private var mangaImportsCompleted = 0
    @ObservationIgnored private var mangaImportTotal = 0

    init(mangaImporter: MokuroImportWorker = .shared) {
        self.mangaImporter = mangaImporter
    }
    
    func loadBooks() {
        do {
            let hidden = HttpSyncCloudBooks.shared.hiddenInstalledSyncIds
            books = try BookStorage.loadAllBooks().filter { book in
                guard let identity = syncId(for: book) else { return true }
                return !hidden.contains(identity)
            }
            backfillMissingCovers()
            loadBookProgress()
            loadShelves()
            loadTranslationBadges()
        } catch {
            showError(message: error.localizedDescription)
        }
    }

    private func loadTranslationBadges() {
        translationsTask?.cancel()
        let ids = Set(books.map(\.id))
        pretranslatedBookIds.formIntersection(ids)
        guard let directory = try? BookStorage.getBooksDirectory() else { return }
        let inputs = books.compactMap { book -> BookTranslationAvailability.Book? in
            guard let folder = book.folder, let identity = syncId(for: book) else { return nil }
            return .init(id: book.id, root: directory.appendingPathComponent(folder), syncId: identity)
        }
        translationsTask = Task { [weak self] in
            let available = await Task.detached(priority: .utility) {
                BookTranslationAvailability.shared.load(inputs)
            }.value
            guard !Task.isCancelled else { return }
            self?.pretranslatedBookIds = available
        }
    }

    /// Synced books often arrive without a usable cover (cross-platform / ッツ payloads omit it),
    /// so the shelf shows them blank. Generate one the first time we encounter such a book —
    /// mokuro: a page-1 thumbnail; EPUB: a copy of the manifest cover from inside the book — then
    /// persist it so this runs at most once per book. Also heals a metadata cover whose file no
    /// longer exists (deleted by hand, or lost to a failed cover migration). A book that yields
    /// no cover is remembered for the life of the process so the shelf never re-parses it.
    /// Writes the hash-excluded `FileNames.generatedCover`, never a payload-visible name — a
    /// receiver-generated file inside the content hash would make this payload mismatch the
    /// origin's forever. Tolerant of any per-book failure.
    /// The shelf does not wait: parsing a book or scaling a page takes long enough to be felt, and
    /// after a big sync there can be dozens. Each cover appears when it is ready.
    private func backfillMissingCovers() {
        guard let booksDir = try? BookStorage.getBooksDirectory() else { return }
        let missing = books.compactMap { book -> URL? in
            guard let folder = book.folder, !coverBackfillFailed.contains(folder), !coversInProgress.contains(folder) else { return nil }
            let root = booksDir.appendingPathComponent(folder)
            return Self.hasCover(book, root: root) ? nil : root
        }
        guard !missing.isEmpty else { return }
        coversInProgress.formUnion(missing.map(\.lastPathComponent))
        Task { [weak self] in
            for root in missing {
                let cover = await Task.detached(priority: .utility) { Self.generateCover(root: root) }.value
                guard let self else { return }
                self.finishCover(cover, root: root)
            }
        }
    }

    private func finishCover(_ cover: String?, root: URL) {
        let folder = root.lastPathComponent
        coversInProgress.remove(folder)
        // Sync, an edit or a deletion can have changed the book meanwhile.
        guard var metadata = BookStorage.loadMetadata(root: root) else { return }
        if !Self.hasCover(metadata, root: root) {
            guard let cover else {
                coverBackfillFailed.insert(folder)
                return
            }
            metadata.cover = "Books/\(folder)/\(cover)"
            try? BookStorage.save(metadata, inside: root, as: FileNames.metadata)
        }
        if let index = books.firstIndex(where: { $0.folder == folder }) { books[index].cover = metadata.cover }
    }

    private static func hasCover(_ book: BookMetadata, root: URL) -> Bool {
        guard let cover = book.cover else { return false }
        let file = root.appendingPathComponent((cover as NSString).lastPathComponent)
        return FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
    }

    /// Books whose cover generation already failed this process; an EPUB parse per shelf
    /// appearance is far too expensive to repeat for the same answer.
    private var coverBackfillFailed: Set<String> = []
    @ObservationIgnored private var coversInProgress: Set<String> = []

    /// Writes `FileNames.generatedCover` into `root` for either format. Returns the filename on
    /// success (an already-present generated cover counts), nil when no cover could be produced.
    nonisolated private static func generateCover(root: URL) -> String? {
        let files = FileManager.default
        let target = root.appendingPathComponent(FileNames.generatedCover)
        if files.fileExists(atPath: target.path(percentEncoded: false)) {
            return FileNames.generatedCover
        }
        // Made outside the book: one that is deleted meanwhile must not come back as a folder with
        // nothing but a cover, and a cover cut short must not be taken for a finished one.
        let made = files.temporaryDirectory.appendingPathComponent("cover-\(UUID().uuidString).jpg")
        defer { try? files.removeItem(at: made) }
        switch ContentType.detect(bookDir: root) {
        case .mokuro:
            let imagesDir = root.appendingPathComponent(FileNames.mokuroImages)
            guard let names = try? files.contentsOfDirectory(atPath: imagesDir.path(percentEncoded: false)),
                  let first = names.sorted().first(where: { !$0.hasPrefix(".") }),
                  (try? MokuroCover.generateThumbnail(from: imagesDir.appendingPathComponent(first), to: made)) != nil else { return nil }
        case .epub:
            guard let document = try? BookStorage.loadEpub(root),
                  let coverPath = findCoverInManifest(document: document),
                  let source = document.resourceURL(for: coverPath),
                  (try? files.copyItem(at: source, to: made)) != nil else { return nil }
        }
        try? files.moveItem(at: made, to: target)
        return files.fileExists(atPath: target.path(percentEncoded: false)) ? FileNames.generatedCover : nil
    }
    
    func loadShelves() {
        shelves = BookStorage.loadShelves() ?? []
    }
    
    func saveShelves() {
        guard let booksDirectory = try? BookStorage.getBooksDirectory() else { return }
        try? BookStorage.save(shelves, inside: booksDirectory, as: FileNames.shelves)
    }
    
    /// Sync places books on shelves while the list is on screen, so every edit starts from the
    /// file. Saving the list in memory would undo those placements, then upload the loss.
    private func editShelves(_ edit: (inout [BookShelf]) -> Void) {
        var current = BookStorage.loadShelves() ?? shelves
        edit(&current)
        shelves = current
        saveShelves()
    }
    
    func createShelf(name: String) {
        editShelves { shelves in
            if !shelves.contains(where: { $0.name == name }) {
                shelves.append(BookShelf(name: name, bookIds: []))
            }
        }
    }
    
    func deleteShelf(name: String) {
        // Books on the deleted shelf become unshelved — a placement change for each of them.
        var orphanedIds: [UUID] = []
        editShelves { shelves in
            orphanedIds = shelves.first(where: { $0.name == name })?.bookIds ?? []
            shelves.removeAll(where: { $0.name == name })
        }
        for id in orphanedIds {
            if let book = books.first(where: { $0.id == id }), let current = try? currentBook(book) {
                HttpSyncManager.shared.onShelfPlacementChanged(book: current.book, shelfName: nil)
            }
        }
    }
    
    func moveShelves(from source: IndexSet, to destination: Int) {
        // The offsets describe the list on screen; a shelf sync has added since goes last.
        var order = shelves
        order.move(fromOffsets: source, toOffset: destination)
        let names = order.map(\.name)
        editShelves { shelves in
            shelves = names.compactMap { name in shelves.first { $0.name == name } }
                + shelves.filter { !names.contains($0.name) }
        }
    }
    
    func moveBook(_ id: UUID, to name: String?) {
        guard let selected = books.first(where: { $0.id == id }),
              let current = confirmedBook(selected) else { return }
        editShelves { shelves in
            for i in shelves.indices {
                shelves[i].bookIds.removeAll { $0 == id }
            }
            if let name,
               let index = shelves.firstIndex(where: { $0.name == name }) {
                shelves[index].bookIds.append(id)
            }
        }
        // Metadata edits sync immediately (fire-and-forget; no-op when sync is off).
        HttpSyncManager.shared.onShelfPlacementChanged(book: current.book, shelfName: name)
    }
    
    func moveBooks(_ ids: Set<UUID>, to name: String?) {
        for book in books where ids.contains(book.id) {
            moveBook(book.id, to: name)
        }
    }
    
    /// Deletes each book as it is now. Sync may have changed it since it was chosen.
    func deleteBooks(_ ids: Set<UUID>) {
        for book in books where ids.contains(book.id) {
            deleteBook(book)
        }
    }
    
    func shelfSections(sortedBy: SortOption, showReading: Bool = false) -> [ShelfSection] {
        var sections: [ShelfSection] = []
        
        if showReading {
            let reading = books.filter {
                let p = progress(for: $0)
                return p > 0 && p < 0.999
            }
            if !reading.isEmpty {
                sections.append(ShelfSection(
                    shelf: BookShelf(name: "Reading", bookIds: []),
                    books: sortBooks(reading, by: sortedBy),
                    isReading: true
                ))
            }
        }
        
        for shelf in shelves {
            let shelvedBooks = books.filter { shelf.bookIds.contains($0.id) }
            sections.append(ShelfSection(shelf: shelf, books: sortBooks(shelvedBooks, by: sortedBy)))
        }
        
        let shelvedIds = Set(shelves.flatMap { $0.bookIds })
        let unshelved = books.filter { !shelvedIds.contains($0.id) }
        sections.append(ShelfSection(shelf: nil, books: sortBooks(unshelved, by: sortedBy)))
        
        return sections
    }
    
    func sortBooks(_ books: [BookMetadata], by option: SortOption) -> [BookMetadata] {
        switch option {
        case .recent:
            return books.sorted { $0.lastAccess > $1.lastAccess }
        case .title:
            return books.sorted { ($0.title ?? "").localizedStandardCompare($1.title ?? "") == .orderedAscending }
        }
    }
    
    func sortedBooks(by option: SortOption) -> [BookMetadata] {
        sortBooks(books, by: option)
    }
    
    private func loadBookProgress() {
        guard let directory = try? BookStorage.getBooksDirectory() else {
            return
        }

        for book in books {
            guard let folder = book.folder else {
                continue
            }
            let root = directory.appendingPathComponent(folder)

            let bookInfo = BookStorage.loadBookInfo(root: root)
            let bookmark = BookStorage.loadBookmark(root: root)

            if let total = bookInfo?.characterCount, total > 0,
               let current = bookmark?.characterCount {
                // A position past the end (a stale bookmark or another device's count) reads as finished.
                bookProgress[book.id] = min(1, max(0, Double(current) / Double(total)))
                // For mokuro books characterCount is a page count (bookmark = page + 1), so surface
                // a human page label instead of the EPUB percentage.
                if book.resolvedContentType == .mokuro {
                    let page = min(max(current, 1), total)
                    bookPageLabel[book.id] = "p. \(page) / \(total)"
                } else {
                    bookPageLabel[book.id] = nil
                }
            } else {
                bookProgress[book.id] = 0.0
                let pages = bookInfo?.characterCount ?? 0
                bookPageLabel[book.id] = (book.resolvedContentType == .mokuro && pages > 0) ? "p. 1 / \(pages)" : nil
            }
        }
    }

    func progress(for book: BookMetadata) -> Double {
        bookProgress[book.id] ?? 0.0
    }

    /// "p. X / Y" for mokuro books, `nil` for EPUB (which use the percentage label).
    func pageLabel(for book: BookMetadata) -> String? {
        bookPageLabel[book.id]
    }
    
    /// A sync or restore can reuse a folder while a menu or sheet is open.
    /// Check before opening a journal or migrating legacy IDs. Restored metadata
    /// can have exactly the same modification date and byte count as the old copy.
    private func currentBook(_ book: BookMetadata) throws -> (book: BookMetadata, root: URL) {
        guard let folder = book.folder else { throw BookshelfActionError.bookChanged }
        let root = try BookStorage.getBooksDirectory().appendingPathComponent(folder)
        BookStorage.forgetMetadata(root: root)
        guard let current = BookStorage.loadMetadata(root: root),
              current.id == book.id, current.folder == folder,
              current.resolvedContentType == book.resolvedContentType else {
            throw BookshelfActionError.bookChanged
        }
        return (current, root)
    }

    private func confirmedBook(_ book: BookMetadata) -> (book: BookMetadata, root: URL)? {
        do { return try currentBook(book) }
        catch {
            loadBooks()
            showError(message: error.localizedDescription)
            return nil
        }
    }

    /// The reader persists the opened metadata with a new access date. Keep
    /// covers and sync IDs updated since the shelf last appeared.
    func bookForReading(_ selected: BookMetadata) -> BookMetadata? {
        confirmedBook(selected)?.book
    }

    func deleteBook(_ book: BookMetadata) {
        guard let (_, root) = confirmedBook(book) else { return }
        do {
            let installed = try BookStorage.loadAllBooks()
            guard let current = installed.first(where: { $0.id == book.id && $0.folder == book.folder }) else {
                loadBooks()
                showError(message: BookshelfActionError.bookChanged.localizedDescription)
                return
            }
            // Deletion retains statistics and hides the folder in one main-actor turn.
            // A failed local deletion must never enqueue a deletion on other devices.
            try BookStorage.delete(at: root)
            if let title = current.title, let bookSyncId = syncId(for: current),
               !installed.contains(where: { $0.id != current.id && syncId(for: $0) == bookSyncId }) {
                HttpSyncManager.shared.onBookDeleted(
                    syncId: bookSyncId, title: title,
                    contentType: current.resolvedContentType, deletedAt: rfc3339Now()
                )
            }
            books.removeAll { $0.id == book.id }
            editShelves { shelves in
                for i in shelves.indices {
                    shelves[i].bookIds.removeAll { $0 == book.id }
                }
            }
        } catch {
            showError(message: error.localizedDescription)
        }
    }
    
    func importInboxBook(_ url: URL) {
        // The Open In handler's SwiftUI task can end while we still need
        // the source in Documents/Inbox. Only clear it after publication.
        beginEPUBImport([url], inbox: url)
    }

    func importInboxAnkiBackup(_ url: URL) async throws {
        try await AnkiManager.shared.importAnkiBackupAsync(from: url)
        clearConsumedInboxFile(url)
    }

    /// The EPUB files among `picked`, with every folder replaced by the EPUBs inside it at any
    /// depth, in name order.
    nonisolated static func epubs(in picked: [URL]) -> [URL] {
        picked.flatMap { url -> [URL] in
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            guard isFolder, url.pathExtension.lowercased() != "epub" else { return [url] }
            let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            return (walker?.allObjects as? [URL] ?? [])
                .filter { $0.pathExtension.lowercased() == "epub" }
                .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }
    }

    func importBooks(result: Result<[URL], Error>) {
        do { beginEPUBImport(try result.get()) }
        catch { showError(message: error.localizedDescription) }
    }

    @concurrent nonisolated private static func expandEPUBs(_ picked: [URL]) async -> (urls: [URL], folders: [URL]) {
        // Folder grants must survive through the last child import. Picked files
        // are opened individually below so large batches do not exhaust the grants.
        let folders = picked.filter { url in
            guard url.startAccessingSecurityScopedResource() else { return false }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { return true }
            url.stopAccessingSecurityScopedResource()
            return false
        }
        return (epubs(in: picked), folders)
    }

    private func beginEPUBImport(_ picked: [URL], inbox: URL? = nil) {
        guard !picked.isEmpty else { return }
        // Claim this batch synchronously so the next Open In callback waits.
        importBooksProgress = "Preparing EPUBs…"
        Task {
            let (urls, folders) = await Self.expandEPUBs(picked)
            defer {
                folders.forEach { $0.stopAccessingSecurityScopedResource() }
                importBooksProgress = nil
            }
            guard !urls.isEmpty else {
                showError(message: "No EPUB files found.")
                return
            }

            var failed: [String] = [], skipped: [String] = []
            for (index, url) in urls.enumerated() {
                importBooksProgress = "Importing \(index + 1) / \(urls.count)..."
                do {
                    try await processImport(sourceURL: url)
                    if url == inbox { clearConsumedInboxFile(url) }
                } catch {
                    if urls.count == 1 {
                        showError(message: error.localizedDescription)
                        return
                    }
                    if case BookshelfActionError.alreadyInLibrary = error {
                        skipped.append(url.lastPathComponent)
                    } else {
                        failed.append(url.lastPathComponent)
                    }
                }
            }
            loadBooks()

            var problems: [String] = []
            if !failed.isEmpty { problems.append("Failed to import:\n\(failed.joined(separator: "\n"))") }
            if !skipped.isEmpty { problems.append("Already in your library:\n\(skipped.joined(separator: "\n"))") }
            if !problems.isEmpty { showError(message: problems.joined(separator: "\n\n")) }
        }
    }

    func importMangaBundles(result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard !urls.isEmpty else { return }
            pendingMangaImports.append(contentsOf: urls)
            mangaImportTotal += urls.count
            updateMangaImportProgress()
            guard mangaImportTask == nil else { return }
            mangaImportTask = Task {
                defer {
                    mangaImportTask = nil
                    importBooksProgress = nil
                    mangaImportsCompleted = 0
                    mangaImportTotal = 0
                }
                var failed: [String] = []
                while !pendingMangaImports.isEmpty {
                    let url = pendingMangaImports.removeFirst()
                    do {
                        let directory = try BookStorage.getBooksDirectory()
                        let work = Task {
                            try await mangaImporter.importForShelf(from: url, booksDirectory: directory, consent: {
                                try await self.chooseOCR(for: url)
                            }, progress: { page, total in
                                let action = self.isRecognizingManga ? "Recognizing Japanese" : "Preparing images"
                                self.importBooksProgress = "\(action) · \(page) / \(total)"
                            })
                        }
                        activeMangaTask = work
                        let metadata = try await work.value
                        // UI state and sync publication stay on the main actor; extraction,
                        // OCR decoding, image copies and cover generation run on the worker.
                        HttpSyncManager.shared.onBookImported(book: metadata)
                        clearConsumedInboxFile(url)
                    } catch is CancellationError {
                        // Cancelling this volume leaves the remaining queue intact.
                    } catch {
                        failed.append("\(url.lastPathComponent) — \(error.localizedDescription)")
                    }
                    activeMangaTask = nil
                    isRecognizingManga = false
                    ScreenAwake.set(.mangaOCR, false)
                    MokuroLinkDownload.removeConsumedFile(url)
                    mangaImportsCompleted += 1
                    if !pendingMangaImports.isEmpty { updateMangaImportProgress() }
                }
                loadBooks()
                if !failed.isEmpty {
                    showError(message: "Failed to import:\n\(failed.joined(separator: "\n"))")
                }
            }
        } catch {
            showError(message: error.localizedDescription)
        }
    }

    private func chooseOCR(for source: URL) async throws -> MangaOCR.Mode {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            ocrChoice = continuation
            pendingOCRConfirmation = source
        }
    }

    func confirmOCR(fast: Bool) { resolveOCR(fast ? .fast : .accurate) }
    func declineOCR() { resolveOCR(.images) }
    func cancelOCR() {
        activeMangaTask?.cancel()
        if isRecognizingManga { importBooksProgress = "Cancelling…" }
        resolveOCR(nil)
    }

    private func resolveOCR(_ answer: MangaOCR.Mode?) {
        guard let choice = ocrChoice else { return }
        ocrChoice = nil
        pendingOCRConfirmation = nil
        if let answer {
            isRecognizingManga = answer != .images
            ScreenAwake.set(.mangaOCR, isRecognizingManga)
            choice.resume(returning: answer)
        } else {
            choice.resume(throwing: CancellationError())
        }
    }

    private func updateMangaImportProgress() {
        importBooksProgress = "Importing \(mangaImportsCompleted + 1) / \(mangaImportTotal)..."
    }

    /// Remove just the copy handed to this import. A second file may have arrived before
    /// its Open In callback, or still be in use by an asynchronous import.
    func clearConsumedInboxFile(
        _ source: URL,
        documentsDirectory: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    ) {
        guard let documents = documentsDirectory else { return }
        let inbox = documents.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("Inbox", isDirectory: true)
        let file = source.standardizedFileURL
        guard file.deletingLastPathComponent().resolvingSymlinksInPath() == inbox,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              !pendingMangaImports.contains(where: { $0.standardizedFileURL == file }) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    func importRemoteBook(from url: URL) {
        isDownloading = true
        Task {
            defer {
                isDownloading = false
            }
            do {
                let (tempURL, _) = try await URLSession.shared.download(from: url)
                try await processImport(sourceURL: tempURL)
                loadBooks()
            } catch let error as BookshelfActionError {
                showError(message: error.localizedDescription)
            } catch {
                showError(message: "Download failed: \(error.localizedDescription)")
            }
        }
    }
    
    func markRead(book: BookMetadata) {
        guard let (book, url) = confirmedBook(book) else { return }
        guard let bookInfo = BookStorage.loadBookInfo(root: url) else { return }
        
        let bookmark = Bookmark(
            chapterIndex: book.resolvedContentType == .mokuro
                ? max(0, bookInfo.characterCount - 1)
                : bookInfo.chapterInfo.values.compactMap(\.spineIndex).max() ?? 0,
            progress: 1,
            characterCount: bookInfo.characterCount,
            lastModified: Date()
        )
        
        if let id = syncId(for: book) {
            let session = ReadingPositionRepository.shared.open(bookId: id, root: url)
            if let event = session.navigate(bookmark: bookmark, action: "markRead") {
                _ = ReadingPositionRepository.shared.record(root: url, event: event)
            }
        } else {
            try? BookStorage.save(bookmark, inside: url, as: FileNames.bookmark)
        }
        HttpSyncManager.shared.onPageTurnPersisted(book: book)
        loadBookProgress()
    }
    
    func runSasayakiMatch(book: BookMetadata, srtURL: URL, searchWindow: Int) async throws -> SasayakiMatchData {
        guard book.resolvedContentType == .epub else {
            throw BookshelfActionError.epubRequired
        }
        let rootURL = try currentBook(book).root
        let result = try await Task.detached(priority: .userInitiated) {
            let accessing = srtURL.startAccessingSecurityScopedResource()
            defer {
                if accessing {
                    srtURL.stopAccessingSecurityScopedResource()
                }
            }
            let srtData = try MediaImporter.subtitle(srtURL)
            let cues = try SasayakiParser.parseCues(from: srtData)
            return try SasayakiMatcher.match(
                rootURL: rootURL,
                cues: cues,
                searchWindow: searchWindow
            )
        }.value
        // Matching can outlive the sheet, so verify ownership again before saving.
        let destination = try currentBook(book).root
        try BookStorage.save(result, inside: destination, as: FileNames.sasayakiMatch)
        return result
    }
    
    func loadSasayakiMatch(book: BookMetadata) -> SasayakiMatchData? {
        guard let root = try? currentBook(book).root else { return nil }
        return BookStorage.loadSasayakiMatch(root: root)
    }
    
    private func processImport(sourceURL: URL) async throws {
        guard let book = try await importEPUB(from: sourceURL, into: BookStorage.getBooksDirectory()) else {
            throw BookshelfActionError.alreadyInLibrary
        }
        HttpSyncManager.shared.onBookImported(book: book)
    }

    /// Keep the EPUBKit document and the slow file work on the worker. A private
    /// staging directory survives until publication or a failed/cancelled import.
    @concurrent nonisolated func importEPUB(from source: URL, into books: URL) async throws -> BookMetadata? {
        try Task.checkCancellation()
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent("EPUB-\(UUID())", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }

        // EPUBKit extracts an archive beside this private copy. For an unpacked
        // .epub directory the copy itself is the root, with no second unzip needed.
        let local = staging.appendingPathComponent("book.epub")
        try files.copyItem(at: source, to: local)
        let document = try BookStorage.loadEpub(local)
        guard let title = document.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BookshelfActionError.missingTitle
        }
        let root = document.directory
        var coverName: String?
        if let coverPath = Self.findCoverInManifest(document: document),
           let source = document.resourceURL(for: coverPath) {
            var target = root.appendingPathComponent(source.lastPathComponent)
            if target.standardizedFileURL.resolvingSymlinksInPath() != source {
                // Keep an unrelated root resource with the same basename.
                if files.fileExists(atPath: target.path) {
                    target = root.appendingPathComponent("cover-\(UUID()).\(source.pathExtension)")
                }
                try files.copyItem(at: source, to: target)
            }
            coverName = target.lastPathComponent
        }
        let info = BookProcessor.process(document: document)
        return try await publishEPUB(root: root, title: title, coverName: coverName, info: info, into: books)
    }

    /// Sync or another import can finish during extraction. Resolve collisions
    /// and move the staged book in one uninterrupted main-actor turn.
    private func publishEPUB(root: URL, title: String, coverName: String?, info: BookInfo,
                             into books: URL) throws -> BookMetadata? {
        try Task.checkCancellation()
        let files = FileManager.default
        // Sync installs a book under its sync ID rather than its title, so look at every book.
        // A folder is also taken while its sync ID belongs to another book: two books sharing
        // one would share a reading position, and deleting either would delete both.
        let installed = BookStorage.books(in: books)
        if installed.contains(where: { $0.resolvedContentType == .epub && $0.title == title }) { return nil }
        let usedSyncIds = Set(installed.compactMap { syncId(for: $0) })
        let safeTitle = MokuroImporter.sanitizeFileName(title)
        var bookFolder = books.appendingPathComponent(safeTitle, isDirectory: true)
        var suffix = 0
        while bookFolder.lastPathComponent.caseInsensitiveCompare(FileNames.shelves) == .orderedSame
                || files.fileExists(atPath: bookFolder.path)
                || deriveSyncId(title, folderName: bookFolder.lastPathComponent).map(usedSyncIds.contains) == true {
            suffix += 1
            bookFolder = books.appendingPathComponent("\(safeTitle)-\(suffix)", isDirectory: true)
        }

        let coverURL = coverName.map { "Books/\(bookFolder.lastPathComponent)/\($0)" }
        let metadata = BookMetadata(
            title: title,
            cover: coverURL,
            folder: bookFolder.lastPathComponent,
            lastAccess: Date(),
            contentType: .epub,
            importedAt: rfc3339Now(),
            syncId: deriveSyncId(title, folderName: bookFolder.lastPathComponent)
        )
        try BookStorage.save(metadata, inside: root, as: FileNames.metadata)
        try BookStorage.save(info, inside: root, as: FileNames.bookinfo)
        try files.createDirectory(at: books, withIntermediateDirectories: true)
        try files.moveItem(at: root, to: bookFolder)
        BookStorage.invalidateBookTranslations(at: bookFolder)
        return metadata
    }

    nonisolated private static func findCoverInManifest(document: EPUBDocument) -> String? {
        // EPUB3
        // <item href="Images/embed0028_HD.jpg" properties="cover-image" id="embed0028_HD" media-type="image/jpeg"/>
        if let coverItem = document.manifest.items.values.first(where: { $0.property?.contains("cover-image") == true }) {
            return coverItem.path
        }
        
        // EPUB2
        // <meta name="cover" content="cover"/>
        // <item id="cover" href="cover.jpeg" media-type="image/jpeg"/>
        if let coverId = document.metadata.coverId,
           let coverItem = document.manifest.items[coverId] {
            return coverItem.path
        }
        
        // fallbacks in case the epub doesn't conform to any standards
        let imageTypes: [EPUBMediaType] = [.jpeg, .png, .gif, .svg]
        if let coverItem = document.manifest.items.values.first(where: { $0.id.lowercased().contains("cover") }),
           imageTypes.contains(coverItem.mediaType) {
            return coverItem.path
        }
        if let firstImage = document.manifest.items.values.first(where: { imageTypes.contains($0.mediaType) }) {
            return firstImage.path
        }
        
        return nil
    }
    
    private func showError(message: String) {
        errorMessage = message
        shouldShowError = true
    }
    
    private func showSuccess(message: String) {
        successMessage = message
        shouldShowSuccess = true
    }
}

struct ShelfSection: Identifiable {
    let shelf: BookShelf?
    var books: [BookMetadata]
    var isReading: Bool = false
    
    var id: String {
        if isReading {
            return "__reading__"
        }
        return shelf.map { "shelf:\($0.name)" } ?? "unshelved"
    }
}
