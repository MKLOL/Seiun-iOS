import CryptoKit
import Foundation
import Observation
import UIKit

@Observable @MainActor
final class FirstLaunchSetup {
    static let shared = FirstLaunchSetup()

    private let defaults: UserDefaults
    private static let finishedKey = "suiManga.tutorial.completed"
    private(set) var isPresented: Bool
    /// True while the welcome sheet is actually on screen (suppressed in non-tutorial UI tests).
    var isShowingSheet: Bool {
        isPresented && (!HoshiAutomation.isTesting || HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_TUTORIAL"] == "1")
    }
    /// Stays true until UIKit completes dismissing the welcome sheet so another full-screen cover never collides with it.
    private(set) var isWaitingForSheetDismissal = false
    var isBlockingPresentation: Bool { isShowingSheet || isWaitingForSheetDismissal }
    private(set) var isOpening = false
    private(set) var errorMessage: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Returning readers keep their existing shelf. They can replay the tutorial in Settings.
        isPresented = !defaults.bool(forKey: Self.finishedKey) && !defaults.bool(forKey: "firstLaunchSetup.hasLaunched")
    }

    func showTutorial() {
        errorMessage = nil
        isWaitingForSheetDismissal = false
        isPresented = true
    }

    func finish() {
        if isShowingSheet { isWaitingForSheetDismissal = true }
        defaults.set(true, forKey: Self.finishedKey)
        isPresented = false
    }

    func didDismissSheet() {
        isWaitingForSheetDismissal = false
    }

    func openSample() async -> BookMetadata? {
        guard !isOpening else { return nil }
        isOpening = true
        errorMessage = nil
        defer { isOpening = false }
        do {
            return try await TutorialManga.install()
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

@MainActor enum TutorialManga {
    nonisolated static let glossaryTitle = "The Bookmark Cat Glossary"

    static func install() async throws -> BookMetadata {
        guard let manga = NSDataAsset(name: "BookmarkCat"),
              let glossary = NSDataAsset(name: "BookmarkCatGlossary") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let library = try BookStorage.getBooksDirectory()
        let dictionaries = try BookStorage.getAppDirectory().appendingPathComponent("Dictionaries/Term", isDirectory: true)
        let book = try await install(manga: manga.data, glossary: glossary.data, books: library,
                                     dictionaries: dictionaries, registerTutorial: true)
        DictionaryManager.shared.loadDictionaries()
        DictionaryManager.shared.rebuildLookupQuery()
        return book
    }

    nonisolated static func install(manga: Data, glossary: Data, books: URL, dictionaries: URL,
                                    registerTutorial: Bool = false) async throws -> BookMetadata {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let comic = work.appendingPathComponent("The Bookmark Cat.cbz")
        try manga.write(to: comic)
        let book: BookMetadata
        if registerTutorial, NSDataAsset(name: "BookmarkCat")?.data == manga {
            book = try await MokuroImportWorker.shared.installBookmarkCat(from: comic, books: books)
        } else {
            book = try await MokuroImportWorker.shared.importBundle(from: comic, booksDirectory: books)
        }
        let destination = dictionaries.appendingPathComponent(glossaryTitle, isDirectory: true)
        // Preserve any dictionary the reader already keeps under this name.
        if !FileManager.default.fileExists(atPath: destination.path) {
            let archive = work.appendingPathComponent("glossary.zip")
            try glossary.write(to: archive)
            _ = try DictionaryDownloads.importArchive(at: archive, to: dictionaries)
        }
        return book
    }
}

private extension MokuroImportWorker {
    // Check for an existing folder on the same actor that serializes volume installation.
    // A reader-owned book could share the title and page count and be returned by deduplication.
    func installBookmarkCat(from url: URL, books: URL) throws -> BookMetadata {
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        let previous = try? FileManager.default.contentsOfDirectory(atPath: books.path)
        let book = try importBundle(from: url, booksDirectory: books)
        if let previous, let folder = book.folder, !previous.contains(folder) {
            BookmarkCatDemo.register(id: book.id, root: books.appendingPathComponent(folder))
        }
        return book
    }
}

/// The bundled comic is the only place that opts into bubble-specific presentation. Neither
/// a book title nor metadata supplied by a downloaded archive can activate this table.
nonisolated enum BookmarkCatDemo {
    struct Bubble {
        let furigana: Bool?
        var largeDictionary = false
    }

    // Edit the tutorial here. Keys use zero-based Mokuro page and source block indices.
    static let bubbles: [String: Bubble] = [
        "p0b0": Bubble(furigana: true),                         // 猫 with its reading
        "p1b0": Bubble(furigana: nil, largeDictionary: true),  // しおり lookup lesson
        "p2b0": Bubble(furigana: false)                         // 読もう without a hint
    ]

    private static let key = "seiun.bookmarkCat.installation"

    private struct Installation: Codable {
        let id: UUID
        let digests: [Data]
    }

    /// Keep the identity on this device, outside the book and any imported JSON. Only the
    /// marked book needs these file reads, all performed on the reader’s parsing worker.
    private static func digests(root: URL) -> [Data]? {
        let paths = [FileNames.mokuro] + (1...3).map { "\(FileNames.mokuroImages)/page-\($0).jpg" }
        return try? paths.map { path in
            let url = root.appendingPathComponent(path)
            let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard info.isRegularFile == true, let size = info.fileSize, size < 4_000_000 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return Data(SHA256.hash(data: try Data(contentsOf: url)))
        }
    }

    static func register(id: UUID, root: URL, defaults: UserDefaults = .standard) {
        guard let digests = digests(root: root),
              let data = try? JSONEncoder().encode(Installation(id: id, digests: digests)) else { return }
        defaults.set(data, forKey: key)
    }

    static var registeredID: UUID? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return (try? JSONDecoder().decode(Installation.self, from: data))?.id
    }

    static func matches(id: UUID, root: URL, defaults: UserDefaults = .standard) -> Bool {
        guard let data = defaults.data(forKey: key),
              let recorded = try? JSONDecoder().decode(Installation.self, from: data),
              recorded.id == id else { return false }
        return digests(root: root) == recorded.digests
    }

    @MainActor static func dictionaryStyle(enabled: Bool, block: String?, base: PopupCardStyle) -> PopupCardStyle? {
        guard enabled, let block, bubbles[block]?.largeDictionary == true else { return nil }
        var card = base.normalized
        card.width = max(card.width ?? 0, 420)
        card.height = max(card.height ?? 0, 360)
        card.fontScale = max(card.fontScale ?? 1, 1.3)
        return card
    }
}
