//
//  BackupView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import EPUBKit
import SwiftUI
import UniformTypeIdentifiers
import ZipArchive

/// The ZIP payload is unchanged. Only the suggested name of new exports changes.
nonisolated enum BackupArchive {
    static let fileExtension = "seiun"
    static let supportedExtensions = [fileExtension, "suimanga", "hoshi"]

    static func fileName(folder: String, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return "\(folder)_\(formatter.string(from: now)).\(fileExtension)"
    }

    static let restoreTypes: [UTType] = {
        var types: Set<UTType> = [UTType(exportedAs: "com.ristache.seiun.backup")]
        for ext in supportedExtensions {
            // Files can still have another reader’s type or a dynamic type supplied by iOS.
            types.formUnion(UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: .data))
            if let inferred = UTType(filenameExtension: ext) { types.insert(inferred) }
        }
        return Array(types)
    }()
}

struct BackupView: View {
    @State private var isExporting = false
    @State private var isImporting = false
    @State private var exportURL: URL?
    @State private var target = ""
    @State private var isLoading = false
    @State private var loadingString = ""
    @State private var operation: Task<Void, Never>?
    /// Leaving this screen abandons an operation, but it may end after the next one has begun.
    @State private var operationID = UUID()
    @State private var pendingRestore: URL?
    @State private var alertTitle = "Not restored"
    @State private var alertMessage: String?
    
    var body: some View {
        List {
            Section("Books") {
                Button("Backup") {
                    backupFolder(folder: "Books")
                }
                Button("Restore") {
                    target = "Books";
                    isImporting = true
                }
            }
            
            Section {
                Button("Backup") {
                    backupFolder(folder: "Dictionaries")
                }
                Button("Restore") {
                    target = "Dictionaries";
                    isImporting = true
                }
            } header: {
                Text("Dictionaries")
            } footer: {
                Text("Restoring will overwrite the current collection.")
            }
        }
        .seiunSettingsScreen()
        .fileMover(isPresented: $isExporting, file: exportURL) { result in
            switch result {
            case .success:
                exportURL = nil
            case .failure:
                cleanup()
            }
        } onCancellation: {
            cleanup()
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: BackupArchive.restoreTypes
        ) { result in
            if case .success(let url) = result {
                pendingRestore = url
            }
        }
        // Restoring replaces everything of that kind on this device, so the file is named
        // and confirmed before anything is touched.
        .confirmationDialog(
            target == "Books" ? "Replace all books?" : "Replace all dictionaries?",
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
            titleVisibility: .visible,
            presenting: pendingRestore
        ) { url in
            Button("Restore", role: .destructive) { restoreFolder(from: url, to: target) }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text(target == "Books"
                 ? "The books, bookmarks and reading history on this device will be replaced by “\(url.lastPathComponent)”."
                 : "The dictionaries on this device will be replaced by “\(url.lastPathComponent)”.")
        }
        .alert(alertTitle, isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
        .disabled(isLoading)
        .navigationBarBackButtonHidden(isLoading)
        .overlay {
            if isLoading {
                LoadingOverlay(loadingString)
            }
        }
        .navigationTitle("Backup")
        .onDisappear {
            // The document mover owns the exported file until its completion/cancellation callback.
            // A cancelled archive stops before it would clear the overlay itself.
            if !isExporting { operation?.cancel(); operation = nil; cleanup(); isLoading = false }
        }
    }
    
    private func backupFolder(folder: String) {
        isLoading = true
        loadingString = "Archiving..."
        guard let directory = try? BookStorage.getAppDirectory().appendingPathComponent(folder) else {
            isLoading = false
            alertTitle = "Backup failed"
            alertMessage = "Could not locate the \(folder.lowercased()) folder."
            return
        }
        let previous = operation, id = UUID()
        previous?.cancel()
        operationID = id
        operation = Task.detached {
            await previous?.value
            guard !Task.isCancelled else { return }
            let fm = FileManager.default
            guard fm.fileExists(atPath: directory.path(percentEncoded: false)) else {
                await MainActor.run {
                    guard operationID == id else { return }
                    isLoading = false
                    alertTitle = "Nothing to back up"
                    alertMessage = "There are no \(folder.lowercased()) on this device yet."
                }
                return
            }
            let archiveName = BackupArchive.fileName(folder: folder)
            let tempURL = fm.temporaryDirectory.appendingPathComponent(archiveName)
            guard createBackup(of: directory, folder: folder, at: tempURL, fileManager: fm) else {
                try? fm.removeItem(at: tempURL)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard operationID == id else { return }
                    isLoading = false
                    alertTitle = "Backup failed"
                    alertMessage = "Could not create the backup archive. Check available storage and try again."
                }
                return
            }
            
            guard !Task.isCancelled else { try? fm.removeItem(at: tempURL); return }
            await MainActor.run {
                guard !Task.isCancelled else { try? fm.removeItem(at: tempURL); return }
                exportURL = tempURL
                isLoading = false
                isExporting = true
            }
        }
    }
    
    private func cleanup() {
        if let exportURL {
            try? FileManager.default.removeItem(at: exportURL)
        }
        exportURL = nil
    }
    
    private func restoreFolder(from url: URL, to folder: String) {
        if folder == "Dictionaries", DictionaryManager.shared.isImporting || DictionaryManager.shared.isUpdating {
            alertTitle = "Not restored"
            alertMessage = "Wait for dictionary imports and updates to finish before restoring."
            return
        }
        if folder == "Books", HttpSyncActiveBooks.hasAny {
            alertTitle = "Not restored"
            alertMessage = "Close any open book before restoring a backup."
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        isLoading = true
        loadingString = "Restoring..."
        guard let destination = try? BookStorage.getAppDirectory().appendingPathComponent(folder) else {
            isLoading = false
            if scoped { url.stopAccessingSecurityScopedResource() }
            alertTitle = "Not restored"
            alertMessage = "Could not locate the \(folder.lowercased()) folder."
            return
        }
        let suspendSync = folder == "Books"
        let suspension = suspendSync ? HttpSyncManager.shared.beginLibraryRestore() : nil
        let previous = operation, id = UUID()
        previous?.cancel()
        operationID = id
        operation = Task.detached {
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            await previous?.value // it may be putting its library in place
            let fm = FileManager.default
            // Unzip into a temp staging dir FIRST and only swap it into place if it fully succeeds.
            // The old code deleted the live library before unzipping and ignored the unzip result, so
            // a corrupt/truncated archive (or a disk-full mid-unzip) wiped everything with no recovery.
            let staging = fm.temporaryDirectory.appendingPathComponent("hoshi-restore-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: staging) }
            let ok: Bool
            do {
                try ArchiveExtractor.unzip(url, to: staging)
                ok = true
            } catch {
                ok = false
            }
            // Require at least one NON-hidden entry: a corrupt archive that only yields junk like
            // `.DS_Store` / `__MACOSX` must not count as a successful extraction (it would still
            // replace the live library with effectively-empty content).
            let staged = (try? fm.contentsOfDirectory(atPath: staging.path(percentEncoded: false))) ?? []
            let extractedSomething = staged.contains { !$0.hasPrefix(".") && $0 != "__MACOSX" }
            let restored: Bool
            var failure: String?
            var damaged = (kept: [String](), lost: [String]())
            if ok && extractedSomething && !Task.isCancelled {
                // Both kinds of backup share one file type. A dictionary backup restored as
                // books would replace the whole library with dictionary folders.
                if backupMatches(folder, staging: staging, fileManager: fm) {
                    if folder == "Books" {
                        // Strip transient HTTP sync caches from restored backups so stale sync
                        // bookkeeping from another install never conflicts with this device.
                        for name in staged where name.hasPrefix(".http_sync") || name == ".http-sync-downloads" {
                            try? fm.removeItem(at: staging.appendingPathComponent(name))
                        }
                    }
                    do {
                        damaged = try prepareRestoredFolder(folder, staging: staging, live: destination, fileManager: fm)
                        try replaceRestoredFolder(staging: staging, destination: destination, fileManager: fm)
                        restored = true
                    } catch {
                        restored = false
                        failure = "The backup could not be put in place. Nothing was changed."
                    }
                } else {
                    restored = false
                    failure = "This file does not contain a complete backup of \(folder.lowercased()). Nothing was changed."
                }
            } else {
                restored = false
                if !Task.isCancelled { failure = "The backup could not be read. Nothing was changed." }
            }
            await MainActor.run {
                let shown = operationID == id
                if shown {
                    isLoading = false
                    alertTitle = restored ? "Restored" : "Not restored"
                    alertMessage = failure
                }
                if restored {
                    var notes: [String] = []
                    if !damaged.kept.isEmpty {
                        notes.append("These \(folder.lowercased()) are damaged in the backup, so the copies on this device were kept:\n\(damaged.kept.joined(separator: "\n"))")
                    }
                    if !damaged.lost.isEmpty {
                        notes.append("These \(folder.lowercased()) are damaged in the backup and could not be restored:\n\(damaged.lost.joined(separator: "\n"))")
                    }
                    if shown, !notes.isEmpty { alertMessage = notes.joined(separator: "\n\n") }
                    if folder == "Books" {
                        BookStorage.clearDecodedFiles()
                        NotificationCenter.default.post(name: .readingStatisticsChanged, object: destination)
                    } else {
                        DictionaryManager.shared.loadDictionaries()
                        DictionaryManager.shared.rebuildLookupQuery()
                    }
                    NotificationCenter.default.post(name: .hoshiLibraryChanged, object: nil)
                }
                if let suspension { HttpSyncManager.shared.endLibraryRestore(suspension) }
            }
        }
    }
}

/// Archives `directory` without what is of no use after a restore: partial downloads, work the
/// app has not finished, and folders in Books that are not a book.
nonisolated func createBackup(of directory: URL, folder: String, at archive: URL, fileManager fm: FileManager = .default) -> Bool {
    let zip = SSZipArchive(path: archive.path(percentEncoded: false))
    guard zip.open(), let items = fm.enumerator(atPath: directory.path(percentEncoded: false)) else { return false }
    func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }
    func isLeftOut(_ item: URL, level: Int) -> Bool {
        let name = item.lastPathComponent
        guard folder == "Books" else { return level == 2 && name.hasPrefix(DictionaryDownloads.stagingPrefix) }
        guard level == 1 else { return false }
        if name == ".http-sync-downloads" || BookStorage.unfinishedPrefixes.contains(where: name.hasPrefix) { return true }
        return !name.hasPrefix(".") && isDirectory(item)
            && !fm.fileExists(atPath: item.appendingPathComponent(FileNames.metadata).path(percentEncoded: false))
    }
    var succeeded = true
    while succeeded, !Task.isCancelled, let path = items.nextObject() as? String {
        let item = directory.appendingPathComponent(path)
        if isLeftOut(item, level: items.level) { items.skipDescendants(); continue }
        succeeded = autoreleasepool {
            let source = item.path(percentEncoded: false)
            guard isDirectory(item) else {
                // Sync can replace or remove a file while the archive is being written.
                return zip.writeFile(atPath: source, withFileName: path, withPassword: nil) || !fm.fileExists(atPath: source)
            }
            guard (try? fm.contentsOfDirectory(atPath: source))?.isEmpty == true else { return true }
            return zip.writeFolder(atPath: source, withFolderName: path, withPassword: nil)
        }
    }
    return zip.close() && succeeded && !Task.isCancelled
}

nonisolated private func visibleDirectories(in root: URL, _ fm: FileManager) throws -> [URL] {
    try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
        .filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
}

/// The book in `root` when the bookshelf could open it. It is complete when no file is missing: many
/// novels list a chapter their archive never had, and some manga a page. The reader opens all the others.
nonisolated private func readableBook(at root: URL) -> (book: BookMetadata, complete: Bool)? {
    func nonemptyFile(_ file: URL) -> Bool {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && (values.fileSize ?? 0) > 0
    }
    guard let data = try? Data(contentsOf: root.appendingPathComponent(FileNames.metadata)),
          let book = try? JSONDecoder().decode(BookMetadata.self, from: data),
          book.folder == root.lastPathComponent else { return nil }
    // Verify the files the reader will actually open. A leftover container must not pass for a book.
    var complete = true
    switch book.resolvedContentType {
    case .epub:
        guard let document = try? BookStorage.loadEpub(root), !document.spine.items.isEmpty else { return nil }
        let present = document.spine.items.count { item in
            guard let path = document.manifest.items[item.idref]?.path, let file = document.resourceURL(for: path) else { return false }
            return nonemptyFile(file)
        }
        guard present > 0 else { return nil }
        complete = present == document.spine.items.count
    case .mokuro:
        let sidecar = root.appendingPathComponent(FileNames.mokuro)
        guard let data = try? Data(contentsOf: sidecar, options: .mappedIfSafe),
              let volume = try? JSONDecoder().decode(RawMokuro.self, from: data),
              !volume.pages.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = MangaImageScheme.scheme
        components.host = MangaImageScheme.host
        let present = volume.pages.count { page in
            let path = String(page.imgPath.drop(while: { $0 == "/" }))
            components.path = "/" + path
            guard let url = components.url,
                  let file = MangaImageScheme.resolveFile(url: url, bookRoot: root, allowedImagePaths: [path]) else { return false }
            return nonemptyFile(file)
        }
        guard present > 0 else { return nil }
        complete = present == volume.pages.count
    }
    return (book, complete)
}

nonisolated private func isCompleteDictionary(at root: URL) -> Bool {
    guard DictionaryDownloads.isImportedDictionary(at: root),
          let data = try? Data(contentsOf: root.appendingPathComponent("index.json")) else { return false }
    return (try? JSONDecoder().decode(DictionaryIndex.self, from: data)) != nil
}

/// Whether an unpacked backup holds this kind of collection, with at least one book or dictionary
/// that can be used after the swap. Empty dictionary kind folders exist even on a fresh install.
nonisolated func backupMatches(_ folder: String, staging: URL, fileManager fm: FileManager) -> Bool {
    guard let entries = try? visibleDirectories(in: staging, fm) else { return false }
    let roots = entries.filter { $0.lastPathComponent != "__MACOSX" }
    switch folder {
    case "Books":
        return roots.contains { readableBook(at: $0) != nil }
    case "Dictionaries":
        return roots.allSatisfy {
            DictionaryType(rawValue: $0.lastPathComponent) != nil
                && !fm.fileExists(atPath: $0.appendingPathComponent(FileNames.metadata).path)
        } && roots.contains { ((try? visibleDirectories(in: $0, fm)) ?? []).contains(where: isCompleteDictionary) }
    default: return false
    }
}

/// Removes what a restore cannot use from an unpacked backup, so one damaged book or dictionary
/// does not keep all the others from being restored. The restore replaces everything on this
/// device, so an intact copy in `live` takes the damaged one's place. Returns the names of the
/// damaged ones that were kept that way and of those that are lost.
nonisolated func prepareRestoredFolder(_ folder: String, staging: URL, live: URL, fileManager fm: FileManager) throws -> (kept: [String], lost: [String]) {
    var kept: [String] = [], lost: [String] = []
    try? fm.removeItem(at: staging.appendingPathComponent("__MACOSX")) // Finder adds it to a re-zipped backup.
    guard folder == "Books" else {
        for kind in try visibleDirectories(in: staging, fm) {
            for root in try visibleDirectories(in: kind, fm) where !isCompleteDictionary(at: root) {
                let name = root.lastPathComponent, intact = live.appendingPathComponent(kind.lastPathComponent).appendingPathComponent(name)
                try fm.removeItem(at: root)
                if isCompleteDictionary(at: intact) {
                    try fm.copyItem(at: intact, to: root)
                    kept.append(name)
                } else { lost.append(name) }
            }
        }
        return (kept.sorted(), lost.sorted())
    }
    let now = rfc3339Now()
    let library = (try? visibleDirectories(in: live, fm)) ?? []
    // Reads every book on this device, which only a backup with damaged books needs.
    var checked: [(root: URL, book: BookMetadata, complete: Bool)]?
    func installed() -> [(root: URL, book: BookMetadata, complete: Bool)] {
        if let checked { return checked }
        let books = library.compactMap { root in readableBook(at: root).map { (root: root, book: $0.book, complete: $0.complete) } }
        checked = books
        return books
    }
    func liveCopy(of book: BookMetadata?, folder: String) -> (root: URL, book: BookMetadata, complete: Bool)? {
        installed().first { book != nil && $0.book.id == book?.id } ?? installed().first { $0.root.lastPathComponent == folder }
    }
    var restored: [BookMetadata] = [], damaged: [(folder: String, book: BookMetadata?, listed: Bool)] = []
    for root in try visibleDirectories(in: staging, fm) {
        let metadata = root.appendingPathComponent(FileNames.metadata)
        let staged = readableBook(at: root)
        // A partial copy must not replace an intact one, but it is better than no book at all.
        guard var book = staged?.book, staged?.complete == true || liveCopy(of: book, folder: root.lastPathComponent)?.complete != true else {
            let title = (try? Data(contentsOf: metadata)).flatMap { try? JSONDecoder().decode(BookMetadata.self, from: $0) }
            damaged.append((root.lastPathComponent, title, fm.fileExists(atPath: metadata.path(percentEncoded: false))))
            try fm.removeItem(at: root)
            continue
        }
        // Restoring a book is importing it again. With its old date, sync would apply a deletion
        // made since the backup and remove the book that was just brought back.
        book.importedAt = now
        try JSONEncoder().encode(book).write(to: metadata, options: .atomic)
        restored.append(book)
    }
    for item in damaged {
        if let (root, book, _) = liveCopy(of: item.book, folder: item.folder) {
            let target = staging.appendingPathComponent(root.lastPathComponent)
            let id = syncId(for: book)
            // The backup may hold the same book again, undamaged, in another folder.
            if !restored.contains(where: { $0.id == book.id || (id != nil && syncId(for: $0) == id) }),
               !fm.fileExists(atPath: target.path(percentEncoded: false)) {
                try fm.copyItem(at: root, to: target)
                restored.append(book)
                kept.append(book.title ?? item.folder)
            }
        } else if item.listed {
            // Without metadata it was never on the shelf, so there is nothing to report.
            lost.append(item.book?.title ?? item.folder)
        }
    }
    return (kept.sorted(), lost.sorted())
}

nonisolated func replaceRestoredFolder(staging: URL, destination: URL, fileManager fm: FileManager) throws {
    try Task.checkCancellation()
    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    let movedDestination = try moveExistingDestinationAside(destination: destination, fileManager: fm)
    do {
        try Task.checkCancellation()
        try fm.moveItem(at: staging, to: destination)
        if destination.lastPathComponent == "Books" {
            // The same book ID and folder can now hold different lessons or none.
            PretranslationStore.shared.invalidateAll()
            EpubTranslationStore.shared.invalidateAll()
        }
        if let movedDestination {
            try? fm.removeItem(at: movedDestination)
        }
    } catch {
        restoreMovedDestination(movedDestination, to: destination, fileManager: fm)
        throw error
    }
}

nonisolated private func moveExistingDestinationAside(destination: URL, fileManager fm: FileManager) throws -> URL? {
    guard fm.fileExists(atPath: destination.path(percentEncoded: false)) else { return nil }
    let backupName = ".hoshi-restore-\(destination.lastPathComponent)-\(UUID().uuidString)"
    let backupURL = destination.deletingLastPathComponent().appendingPathComponent(backupName, isDirectory: true)
    try fm.moveItem(at: destination, to: backupURL)
    return backupURL
}

nonisolated private func restoreMovedDestination(_ movedDestination: URL?, to destination: URL, fileManager fm: FileManager) {
    guard let movedDestination else { return }
    if fm.fileExists(atPath: destination.path(percentEncoded: false)) {
        try? fm.removeItem(at: destination)
    }
    try? fm.moveItem(at: movedDestination, to: destination)
}

/// Recovers any `Books` or `Dictionaries` folder that was moved aside just before a crash during
/// backup restore, or removes leftover moved-aside copies when the replacement succeeded.
nonisolated func recoverInterruptedBackupRestores(in appDirectory: URL, fileManager fm: FileManager = .default) {
    guard let entries = try? fm.contentsOfDirectory(at: appDirectory, includingPropertiesForKeys: nil) else { return }
    for folder in ["Books", "Dictionaries"] {
        let prefix = ".hoshi-restore-\(folder)-"
        let movedAside = entries
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !movedAside.isEmpty else { continue }
        let destination = appDirectory.appendingPathComponent(folder, isDirectory: true)
        if !fm.fileExists(atPath: destination.path(percentEncoded: false)), let newest = movedAside.last {
            try? fm.moveItem(at: newest, to: destination)
            for leftover in movedAside.dropLast() { try? fm.removeItem(at: leftover) }
        } else {
            for leftover in movedAside { try? fm.removeItem(at: leftover) }
        }
    }
}
