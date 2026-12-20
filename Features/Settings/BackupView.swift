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

struct BackupView: View {
    @State private var isExporting = false
    @State private var isImporting = false
    @State private var exportURL: URL?
    @State private var target = ""
    @State private var isLoading = false
    @State private var loadingString = ""
    @State private var operation: Task<Void, Never>?
    @State private var pendingRestore: URL?
    @State private var alertTitle = "Not restored"
    @State private var restoreFailure: String?
    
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
            allowedContentTypes: [UTType(exportedAs: "com.ristache.seiun.backup")]
                + UTType.types(tag: "suimanga", tagClass: .filenameExtension, conformingTo: .data)
                + [UTType(filenameExtension: "hoshi")].compactMap { $0 }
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
        .alert(alertTitle, isPresented: Binding(get: { restoreFailure != nil }, set: { if !$0 { restoreFailure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(restoreFailure ?? "")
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
            restoreFailure = "Could not locate the \(folder.lowercased()) folder."
            return
        }
        operation?.cancel()
        operation = Task.detached {
            let fm = FileManager.default
            guard fm.fileExists(atPath: directory.path(percentEncoded: false)) else {
                await MainActor.run {
                    isLoading = false
                    alertTitle = "Nothing to back up"
                    restoreFailure = "There are no \(folder.lowercased()) on this device yet."
                }
                return
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let archiveName = "\(folder)_\(formatter.string(from: Date())).suimanga"
            let tempURL = fm.temporaryDirectory.appendingPathComponent(archiveName)
            guard SSZipArchive.createZipFile(
                atPath: tempURL.path(percentEncoded: false),
                withContentsOfDirectory: directory.path(percentEncoded: false)
            ) else {
                try? fm.removeItem(at: tempURL)
                await MainActor.run {
                    isLoading = false
                    alertTitle = "Backup failed"
                    restoreFailure = "Could not create the backup archive. Check available storage and try again."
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
            restoreFailure = "Wait for dictionary imports and updates to finish before restoring."
            return
        }
        if folder == "Books", HttpSyncActiveBooks.hasAny {
            alertTitle = "Not restored"
            restoreFailure = "Close any open book before restoring a backup."
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        isLoading = true
        loadingString = "Restoring..."
        guard let destination = try? BookStorage.getAppDirectory().appendingPathComponent(folder) else {
            isLoading = false
            if scoped { url.stopAccessingSecurityScopedResource() }
            alertTitle = "Not restored"
            restoreFailure = "Could not locate the \(folder.lowercased()) folder."
            return
        }
        let suspendSync = folder == "Books"
        if suspendSync {
            HttpSyncManager.shared.cancelSync()
            HttpSyncManager.shared.suspendPolling()
        }
        operation?.cancel()
        operation = Task.detached {
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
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
                isLoading = false
                alertTitle = "Not restored"
                restoreFailure = failure
                if restored {
                    if folder == "Books" {
                        BookStorage.clearDecodedFiles()
                        NotificationCenter.default.post(name: .readingStatisticsChanged, object: destination)
                    } else {
                        DictionaryManager.shared.loadDictionaries()
                        DictionaryManager.shared.rebuildLookupQuery()
                    }
                    NotificationCenter.default.post(name: .hoshiLibraryChanged, object: nil)
                }
                if suspendSync {
                    HttpSyncManager.shared.resumePolling()
                }
            }
        }
    }
}

/// Check the same metadata and files that the bookshelf and dictionary manager will
/// load after the swap. Empty dictionary kind folders exist even on a fresh install.
nonisolated func backupMatches(_ folder: String, staging: URL, fileManager fm: FileManager) -> Bool {
    func directories(in root: URL) throws -> [URL] {
        try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
            .filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
    }
    func nonemptyFile(_ file: URL) -> Bool {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && (values.fileSize ?? 0) > 0
    }
    guard let entries = try? directories(in: staging) else { return false }
    let roots = entries.filter { $0.lastPathComponent != "__MACOSX" }
    let decoder = JSONDecoder()
    switch folder {
    case "Books":
        return !roots.isEmpty && roots.allSatisfy { root in
            guard let data = try? Data(contentsOf: root.appendingPathComponent(FileNames.metadata)),
                  let book = try? decoder.decode(BookMetadata.self, from: data),
                  book.folder == root.lastPathComponent else { return false }
            switch book.resolvedContentType {
            case .epub: return nonemptyFile(root.appendingPathComponent("META-INF/container.xml"))
            case .mokuro:
                let images = root.appendingPathComponent(FileNames.mokuroImages)
                return nonemptyFile(root.appendingPathComponent(FileNames.mokuro))
                    && (try? fm.contentsOfDirectory(at: images, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                        .contains(where: nonemptyFile)) == true
            }
        }
    case "Dictionaries":
        var hasDictionary = false
        for kind in roots {
            guard DictionaryType(rawValue: kind.lastPathComponent) != nil,
                  !fm.fileExists(atPath: kind.appendingPathComponent(FileNames.metadata).path),
                  let dictionaries = try? directories(in: kind) else { return false }
            for dictionary in dictionaries {
                guard DictionaryDownloads.isImportedDictionary(at: dictionary),
                      let data = try? Data(contentsOf: dictionary.appendingPathComponent("index.json")),
                      (try? decoder.decode(DictionaryIndex.self, from: data)) != nil else { return false }
                hasDictionary = true
            }
        }
        return hasDictionary
    default: return false
    }
}

nonisolated func replaceRestoredFolder(staging: URL, destination: URL, fileManager fm: FileManager) throws {
    try Task.checkCancellation()
    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    let movedDestination = try moveExistingDestinationAside(destination: destination, fileManager: fm)
    do {
        try Task.checkCancellation()
        try fm.moveItem(at: staging, to: destination)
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
