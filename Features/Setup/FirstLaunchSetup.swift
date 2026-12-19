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
        let book = try await install(manga: manga.data, glossary: glossary.data, books: library, dictionaries: dictionaries)
        DictionaryManager.shared.loadDictionaries()
        DictionaryManager.shared.rebuildLookupQuery()
        return book
    }

    nonisolated static func install(manga: Data, glossary: Data, books: URL, dictionaries: URL) async throws -> BookMetadata {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let comic = work.appendingPathComponent("The Bookmark Cat.cbz")
        try manga.write(to: comic)
        let book = try await MokuroImportWorker.shared.importBundle(from: comic, booksDirectory: books)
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
