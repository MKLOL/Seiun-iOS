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
        // Returning readers can replay the tutorial in Settings without seeing setup again.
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

    /// Registration outlives the book, including copies deleted before automatic setup.
    /// Share the explicit install's lock, but never present a reader from this path.
    func addWelcomeIfNeeded(restoredIDs: Set<UUID> = []) async -> Bool {
        guard !isBlockingPresentation else { return false }
        if let registered = WelcomeManga.registeredID {
            guard !restoredIDs.isEmpty,
                  !restoredIDs.contains(registered) || WelcomeManga.needsUpgrade else { return false }
        }
        return await openSample(recoverOnly: !restoredIDs.isEmpty) != nil
    }

    func openSample(recoverOnly: Bool = false) async -> BookMetadata? {
        guard !isOpening else { return nil }
        isOpening = true
        errorMessage = nil
        defer { isOpening = false }
        do {
            return try await TutorialManga.install(recoverOnly: recoverOnly)
        } catch {
            if !recoverOnly { errorMessage = error.localizedDescription }
            return nil
        }
    }
}

@MainActor enum TutorialManga {
    nonisolated static let glossaryTitle = "Seiun Welcome Glossary"

    static func install(recoverOnly: Bool = false) async throws -> BookMetadata {
        guard let manga = NSDataAsset(name: "SeiunWelcome"),
              let glossary = NSDataAsset(name: "SeiunWelcomeGlossary") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let library = try BookStorage.getBooksDirectory()
        let dictionaries = try BookStorage.getAppDirectory().appendingPathComponent("Dictionaries/Term", isDirectory: true)
        let book = try await install(manga: manga.data, glossary: glossary.data, books: library,
                                     dictionaries: dictionaries, registerTutorial: true, recoverOnly: recoverOnly)
        DictionaryManager.shared.loadDictionaries()
        DictionaryManager.shared.rebuildLookupQuery()
        return book
    }

    nonisolated static func install(manga: Data, glossary: Data, books: URL, dictionaries: URL,
                                    registerTutorial: Bool = false, recoverOnly: Bool = false) async throws -> BookMetadata {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let comic = work.appendingPathComponent("Seiun Welcome.cbz")
        try manga.write(to: comic)
        let destination = dictionaries.appendingPathComponent(glossaryTitle, isDirectory: true)
        // Preserve any dictionary the reader already keeps under this name.
        if !FileManager.default.fileExists(atPath: destination.path) {
            let archive = work.appendingPathComponent("glossary.zip")
            try glossary.write(to: archive)
            _ = try DictionaryDownloads.importArchive(at: archive, to: dictionaries)
        }
        // Publish and register last, so a failed glossary import can retry next time.
        if registerTutorial, NSDataAsset(name: "SeiunWelcome")?.data == manga {
            return try await MokuroImportWorker.shared.installWelcomeManga(from: comic, books: books, recoverOnly: recoverOnly)
        }
        guard !recoverOnly else { throw CocoaError(.fileReadCorruptFile) }
        return try await MokuroImportWorker.shared.importBundle(from: comic, booksDirectory: books)
    }
}

private extension MokuroImportWorker {
    // A copy imported through Files stays an ordinary book, even if every image matches.
    // Replays reuse the verified tutorial, or install it alongside that copy.
    func installWelcomeManga(from url: URL, books: URL, recoverOnly: Bool) throws -> BookMetadata {
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        let book = try MokuroImporter.importBundle(from: url, booksDirectory: books,
                                                  mode: recoverOnly ? .recoverWelcome : .welcome)
        if let folder = book.folder, book.id != WelcomeManga.registeredID || WelcomeManga.needsUpgrade {
            WelcomeManga.register(id: book.id, root: books.appendingPathComponent(folder))
        }
        return book
    }
}

/// The bundled comic is the only place that opts into bubble-specific presentation. Neither
/// a book title nor metadata supplied by a downloaded archive can activate this table.
nonisolated enum WelcomeManga {
    // The source block numbers stay the same when these pages appear in a spread.
    static let furiganaBlock = "p1b1"
    static let translationBlock = "p1b3"
    static let lesson = Pretranslation(
        bubbleText: "お忘れなく！\n訳を入れておけば\nこんなふうに\n英語でも読めるよ。",
        translation: "Don’t forget! If you add translations in advance, you can read along in English like this.",
        explanation: "〜ておく means to do something in advance. 入れておけば means “if you put it in beforehand.”",
        model: "Seiun"
    )

    private static let key = "seiun.welcomeManga.installation"
    private static let artworkRevision = 2

    private struct Installation: Codable {
        let id: UUID
        let digests: [Data]
        let revision: Int? // The original 1440 × 2080 edition had no revision.
        // Before the on-disk flag, only this device knew which book was local.
        // Keep that first ID when a replay or Books restore changes the current one.
        let originalID: UUID?
    }

    private static func receipt(_ defaults: UserDefaults, key: String) -> Installation? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Installation.self, from: data)
    }

    static func isLocalSample(id: UUID, title: String?, defaults: UserDefaults = .standard) -> Bool {
        switch title {
        case "Seiun Welcome":
            guard let saved = receipt(defaults, key: key) else { return false }
            return id == saved.id || id == saved.originalID
        case "The Bookmark Cat":
            return id == receipt(defaults, key: "seiun.bookmarkCat.installation")?.id
        default:
            return false
        }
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
        let previous = receipt(defaults, key: key)
        guard let digests = digests(root: root),
              let data = try? JSONEncoder().encode(Installation(id: id, digests: digests, revision: artworkRevision,
                                                               originalID: previous?.originalID ?? previous?.id ?? id)) else { return }
        defaults.set(data, forKey: key)
    }

    static var registeredID: UUID? {
        receipt(.standard, key: key)?.id
    }

    static var needsUpgrade: Bool {
        guard let saved = receipt(.standard, key: key) else { return false }
        return (saved.revision ?? 1) < artworkRevision
    }

    static func matches(id: UUID, root: URL, defaults: UserDefaults = .standard) -> Bool {
        guard let recorded = receipt(defaults, key: key),
              recorded.id == id else { return false }
        return digests(root: root) == recorded.digests
    }
}
