// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ViewerCore

/// A single atomic file per video and exact Japanese track. A large series can contain
/// tens of thousands of lines. Read only the episode in use, never all of them at launch.
/// Serializing each read/merge/write also keeps overlapping partial imports lossless.
actor VideoTranslationFiles {
    private func file(root: URL, movieID: String, fingerprint: String) -> URL {
        let key = ContentHash.text(movieID + "|" + fingerprint)
        return root.appendingPathComponent("ImportedSubtitles").appendingPathComponent(key + ".json")
    }

    func read(root: URL, movieID: String, fingerprint: String) throws -> [String: String] {
        let url = file(root: root, movieID: movieID, fingerprint: fingerprint)
        do {
            return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
    }

    // Device-generated replies stay separate from user-imported SRTs, the
    // legacy per-line store and its upload journal. Only open the active track.
    private func localFile(root: URL, movieID: String, fingerprint: String) -> URL {
        let key = ContentHash.text(movieID + "|" + fingerprint)
        return root.appendingPathComponent("LocalSubtitleTranslations").appendingPathComponent(key + ".json")
    }

    func readLocal(root: URL, movieID: String, fingerprint: String) throws -> [String: TranslationEntry] {
        let url = localFile(root: root, movieID: movieID, fingerprint: fingerprint)
        do {
            let entries = try JSONDecoder().decode([String: TranslationEntry].self, from: Data(contentsOf: url))
            guard entries.allSatisfy({ id, entry in
                id == entry.cueID && entry.movieID == movieID && entry.subtitleHash == fingerprint &&
                entry.model == VideoLocalTranslation.model
            }) else { throw CocoaError(.fileReadCorruptFile) }
            return entries
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
    }

    /// Recheck both files in one actor turn. If another translator or an import
    /// got here first, keep its text and let the caller refresh the visible lines.
    func saveLocal(_ batch: [TranslationEntry], root: URL, movieID: String,
                   fingerprint: String) throws -> [TranslationEntry] {
        try Task.checkCancellation()
        let imported = try read(root: root, movieID: movieID, fingerprint: fingerprint)
        var local = try readLocal(root: root, movieID: movieID, fingerprint: fingerprint)
        var inserted: [TranslationEntry] = []
        for entry in batch {
            guard entry.movieID == movieID, entry.subtitleHash == fingerprint,
                  entry.model == VideoLocalTranslation.model else { throw CocoaError(.fileWriteUnknown) }
            guard imported[entry.cueID] == nil, local[entry.cueID] == nil else { continue }
            local[entry.cueID] = entry
            inserted.append(entry)
        }
        guard !inserted.isEmpty else { return [] }
        let url = localFile(root: root, movieID: movieID, fingerprint: fingerprint)
        let data = try JSONEncoder().encode(local)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
        return inserted
    }

    func merge(_ source: URL, root: URL, movieID: String, japanese: String) throws -> Int {
        let url = root.appendingPathComponent("Subtitles").appendingPathComponent(japanese)
        let track = try SubtitleTrack(data: Data(contentsOf: url), filename: japanese)
        let merge = try merged(source, root: root, movieID: movieID, track: track)
        if let data = merge.data {
            try FileManager.default.createDirectory(at: merge.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Task.checkCancellation()
            try data.write(to: merge.destination, options: .atomic)
        }
        return merge.count
    }

    private func merged(_ source: URL, root: URL, movieID: String, track: SubtitleTrack, exported: Bool = false) throws
        -> (count: Int, destination: URL, data: Data?) {
        try Task.checkCancellation()
        let lines = try PretranslatedSRT.parse(MediaImporter.subtitle(source), source: track, exported: exported)
        let existing = try read(root: root, movieID: movieID, fingerprint: track.fingerprint)
        var updated = existing
        for line in lines { updated[line.cue.id] = line.translation }
        try Task.checkCancellation()
        let destination = file(root: root, movieID: movieID, fingerprint: track.fingerprint)
        let data = updated == existing ? nil : try JSONEncoder().encode(updated)
        return (lines.count, destination, data)
    }

    /// The movie is absent while the merge is prepared. Keep the result in the download's
    /// private staging directory until the caller has rechecked the account and movie.
    func stage(_ download: DownloadedVideo, root: URL) throws -> Install {
        let merge = try merged(download.translation, root: root, movieID: download.entry.id, track: download.track, exported: true)
        guard let data = merge.data else { return Install(destination: merge.destination, staged: nil) }
        let staged = download.translation.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".json")
        try Task.checkCancellation()
        try data.write(to: staged, options: .atomic)
        return Install(destination: merge.destination, staged: staged)
    }

    nonisolated struct Install: Sendable {
        let destination: URL
        let staged: URL?

        /// No suspension between publishing the sidecar and committing the library index.
        /// A removed movie may still have locally imported translations to preserve.
        @MainActor func publish(saving snapshot: () throws -> Void) throws {
            guard let staged else { return try snapshot() }
            let fm = FileManager.default
            let folder = destination.deletingLastPathComponent()
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let previous = fm.fileExists(atPath: destination.path) ? folder.appendingPathComponent(UUID().uuidString + ".previous") : nil
            if let previous {
                _ = try fm.replaceItemAt(destination, withItemAt: staged, backupItemName: previous.lastPathComponent,
                                         options: .withoutDeletingBackupItem)
            } else {
                try fm.moveItem(at: staged, to: destination)
            }
            do { try snapshot() }
            catch {
                if let previous { _ = try fm.replaceItemAt(destination, withItemAt: previous) }
                else { try fm.removeItem(at: destination) }
                throw error
            }
            if let previous { try? fm.removeItem(at: previous) }
        }
    }
}
