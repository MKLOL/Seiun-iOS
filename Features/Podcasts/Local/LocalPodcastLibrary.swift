import AVFoundation
import CryptoKit
import Foundation
import Observation
import ViewerCore

/// An audio file the reader added themselves. Nothing here comes from a server.
nonisolated struct LocalPodcastEpisode: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var addedAt: Date
    var durationSeconds: Double
    /// Kept so the player and decoder see the container the file really has.
    var fileExtension: String

    /// The shape the shared player and transcript screen work with.
    var episode: PodcastEpisode {
        PodcastEpisode(id: id, title: title, publishedAt: "", durationSeconds: Int(exactly: durationSeconds.rounded()) ?? 0,
                       status: "ready", transcript: true)
    }
}

nonisolated enum LocalPodcastError: LocalizedError {
    case notAudio, unreadable, storage
    var errorDescription: String? {
        switch self {
        case .notAudio: "That file is not audio this device can play."
        case .unreadable: "Could not read the file. Check that it has finished downloading in Files."
        case .storage: "Could not save the recording. Check the available storage and try again."
        }
    }
}

/// The reader's own recordings and the transcripts made from them on this device.
///
/// Layout under `root`: `library.json` lists the episodes, `positions.json` holds where each
/// one stopped, and `<id>/` holds `audio.<ext>` and, once transcribed, `transcript.json`.
/// Unlike the server library these files are the reader's only copy, so they stay in backups.
@Observable @MainActor final class LocalPodcastLibrary: PodcastMediaLibrary {
    static let shared = LocalPodcastLibrary()
    /// One owner: the device itself.
    nonisolated static let deviceAccount = String(repeating: "0", count: 64)
    nonisolated static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "wav", "aif", "aiff", "caf", "flac"]

    let root: URL
    private(set) var episodes: [LocalPodcastEpisode] = []
    private(set) var revision = 0
    private var transcriptChanges: [String: Int] = [:]
    /// Set if an existing index could not be read or safely backed up: refuse overwrites until relaunch.
    private(set) var writesBlocked = false
    /// Hashing a transcript for every list row would reread its file on each redraw.
    @ObservationIgnored private var transcriptHashes: [String: (revision: Int, hash: String?)] = [:]
    /// Cached in memory so periodic position saves do not synchronously re-read positions.json.
    @ObservationIgnored private var cachedPositions: [String: Double]?
    /// Set if an existing positions.json could not be read so later saves do not wipe it.
    @ObservationIgnored private var positionsBlocked = false
    /// A recording can be playing when transcription or a restore finishes.
    /// Pass its validated timing to the player without another disk read.
    @ObservationIgnored weak var transcriptPlayback: PodcastPlayback?

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalPodcasts", isDirectory: true)
        loadIndex()
    }

    private func loadIndex() {
        let fm = FileManager.default
        if fm.fileExists(atPath: indexURL.path) {
            let data: Data
            do { data = try Data(contentsOf: indexURL) }
            catch {
                // Transient read/protection error: never treat an unreadable file as empty and overwrite it.
                writesBlocked = true
                return
            }
            if let saved = try? Self.decoder.decode([LocalPodcastEpisode].self, from: data) {
                episodes = saved.filter { PodcastRules.validID($0.id) }
                return
            }
            // Move a damaged index aside once so subsequent empty launches never multiply backup copies.
            // If backing it up fails, refuse writes rather than overwriting the original.
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let backup = root.appendingPathComponent("library.unreadable-\(stamp)-\(UUID().uuidString.prefix(8)).json")
            do { try fm.moveItem(at: indexURL, to: backup) }
            catch {
                writesBlocked = true
                return
            }
        }
        rescueOrphanedRecordings()
        if !episodes.isEmpty { try? saveIndex() }
    }

    /// Rebuilds index entries for any `<id>/audio.<ext>` folders still on disk after an index loss or corruption.
    private func rescueOrphanedRecordings() {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return }
        var known = Set(episodes.map(\.id))
        var rescued: [LocalPodcastEpisode] = []
        for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let id = folder.lastPathComponent
            guard PodcastRules.validID(id), !known.contains(id),
                  let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey]) else { continue }
            guard let audio = files.first(where: {
                $0.deletingPathExtension().lastPathComponent == "audio" && Self.audioExtensions.contains($0.pathExtension.lowercased())
            }) else { continue }
            known.insert(id)
            let values = try? audio.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            let addedAt = values?.creationDate ?? values?.contentModificationDate ?? Date()
            let duration = transcript(id)?.duration ?? 0
            rescued.append(LocalPodcastEpisode(
                id: id,
                title: "Recovered recording \(id.prefix(8))",
                addedAt: addedAt,
                durationSeconds: duration,
                fileExtension: audio.pathExtension.lowercased()
            ))
        }
        guard !rescued.isEmpty else { return }
        episodes = (episodes + rescued).sorted { $0.addedAt > $1.addedAt }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]; return encoder
    }
    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder
    }
    private var indexURL: URL { root.appendingPathComponent("library.json") }
    private var positionsURL: URL { root.appendingPathComponent("positions.json") }
    private func directory(_ id: String) -> URL? {
        PodcastRules.validID(id) ? root.appendingPathComponent(id, isDirectory: true) : nil
    }
    func transcriptURL(_ id: String) -> URL? { directory(id)?.appendingPathComponent("transcript.json") }
    func audioURL(_ id: String) -> URL? {
        guard let episode = episodes.first(where: { $0.id == id }) else { return nil }
        return directory(id)?.appendingPathComponent("audio." + episode.fileExtension)
    }
    private func saveIndex() throws {
        guard !writesBlocked else { throw LocalPodcastError.storage }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.encoder.encode(episodes).write(to: indexURL, options: .atomic)
    }

    // MARK: Adding and removing

    @ObservationIgnored private let welcome = WelcomeInstall()

    func addWelcomeIfNeeded(_ source: URL?) async {
        guard !writesBlocked, let source else { return }
        await welcome.once(in: root) {
            // An earlier build could already have imported this recording by hand.
            // Audio IDs are random, so compare the files rather than the displayed names.
            if let existing = await Self.existingWelcome(source, root: root, episodes: episodes) {
                if existing.title == "Seiun Sample" { rename(existing.id, to: BundledMedia.title) }
            } else {
                // Like any other recording, the welcome audio starts without a transcript.
                try await importAudio(from: source, title: BundledMedia.title)
            }
        }
    }

    @concurrent private static func existingWelcome(_ source: URL, root: URL, episodes: [LocalPodcastEpisode]) async -> LocalPodcastEpisode? {
        episodes.first { episode in
            guard episode.fileExtension == source.pathExtension.lowercased() else { return false }
            let copy = root.appendingPathComponent(episode.id).appendingPathComponent("audio." + episode.fileExtension)
            return FileManager.default.contentsEqual(atPath: source.path, andPath: copy.path)
        }
    }

    /// Copies the chosen file into the library. The original stays where the reader keeps it.
    @discardableResult func importAudio(from source: URL, title: String? = nil) async throws -> LocalPodcastEpisode {
        guard !writesBlocked else { throw LocalPodcastError.storage }
        let fileExtension = source.pathExtension.lowercased()
        guard Self.audioExtensions.contains(fileExtension) else { throw LocalPodcastError.notAudio }
        let id = SHA256.hash(data: Data(UUID().uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
        guard let directory = directory(id) else { throw LocalPodcastError.storage }
        let destination = directory.appendingPathComponent("audio." + fileExtension)
        do {
            let details = try await Self.copyAndInspect(source: source, destination: destination)
            let fallback = source.deletingPathExtension().lastPathComponent
            let episode = LocalPodcastEpisode(id: id, title: title ?? PodcastRules.display(details.title) ?? PodcastRules.display(fallback) ?? "Recording",
                                              addedAt: Date(), durationSeconds: details.duration, fileExtension: fileExtension)
            episodes.insert(episode, at: 0)
            do { try saveIndex() } catch { episodes.removeAll { $0.id == id }; throw LocalPodcastError.storage }
            revision += 1
            return episode
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    /// A long recording is hundreds of megabytes; copying and probing it stay off the main actor.
    @concurrent private static func copyAndInspect(source: URL, destination: URL) async throws -> (title: String?, duration: Double) {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            var coordinationError: NSError?
            var copyError: Error?
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { coordinatedURL in
                do {
                    try FileManager.default.copyItem(at: coordinatedURL, to: destination)
                } catch {
                    copyError = error
                }
            }
            if let coordinationError { throw coordinationError }
            if let copyError { throw copyError }
        } catch let error as CocoaError where [.fileReadNoPermission, .fileReadNoSuchFile, .fileReadUnknown].contains(error.code) {
            throw LocalPodcastError.unreadable
        } catch { throw LocalPodcastError.storage }
        let asset = AVURLAsset(url: destination, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let playable = try? await asset.load(.isPlayable), playable,
              let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 else {
            throw LocalPodcastError.notAudio
        }
        let metadata = (try? await asset.load(.commonMetadata)) ?? []
        let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle).first
        let title: String? = if let item { try? await item.load(.stringValue) } else { nil }
        return (title, duration)
    }

    func rename(_ id: String, to title: String) {
        guard let index = episodes.firstIndex(where: { $0.id == id }), let title = PodcastRules.display(title) else { return }
        let previousTitle = episodes[index].title
        episodes[index].title = title
        do { try saveIndex() } catch {
            episodes[index].title = previousTitle
            return
        }
        revision += 1
    }

    func delete(_ id: String) {
        guard !writesBlocked, let directory = directory(id) else { return }
        let previous = episodes
        episodes.removeAll { $0.id == id }
        do {
            try saveIndex()
        } catch {
            episodes = previous
            return
        }
        try? FileManager.default.removeItem(at: directory)
        var rows = positions; rows[id] = nil; positions = rows
        transcriptChanges[id] = nil
        transcriptHashes[id] = nil
        revision += 1
    }

    // MARK: Transcripts

    func transcriptRevision(_ id: String) -> Int { transcriptChanges[id] ?? 0 }

    private func transcriptChanged(_ id: String) {
        revision += 1
        transcriptChanges[id] = revision
        transcriptHashes[id] = nil
    }

    func hasTranscript(_ id: String) -> Bool {
        _ = revision
        guard let url = transcriptURL(id) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func saveTranscript(_ transcript: PodcastTranscript, id: String) throws {
        guard episodes.contains(where: { $0.id == id }), let url = transcriptURL(id),
              let valid = transcript.validated(episodeID: id) else { throw LocalPodcastError.storage }
        guard let data = try? PodcastRules.encoder().encode(valid) else { throw LocalPodcastError.storage }
        try writeTranscript(valid, data: data, to: url)
    }

    /// An automatic transcription or backup restore may finish during the file picker
    /// or replacement alert. Only replace the exact transcript the reader confirmed.
    func installTranscript(_ file: LocalTranscriptImport, replacing expectedHash: String? = nil) throws {
        let id = file.episode.id
        guard !writesBlocked, episodes.contains(file.episode), let url = transcriptURL(id),
              hasTranscript(id) == (expectedHash != nil), transcriptHash(id) == expectedHash else {
            throw TranscriptImportError.changed
        }
        try writeTranscript(file.transcript, data: file.encoded, to: url)
    }

    private func writeTranscript(_ transcript: PodcastTranscript, data: Data, to url: URL) throws {
        guard data.count <= PodcastTranscript.maximumBytes else { throw LocalPodcastError.storage }
        do { try data.write(to: url, options: .atomic) }
        catch { throw LocalPodcastError.storage }
        transcriptPlayback?.setStudyTranscript(transcript)
        transcriptChanged(transcript.episode)
    }

    func removeTranscript(_ id: String) {
        guard let url = transcriptURL(id) else { return }
        try? FileManager.default.removeItem(at: url)
        transcriptChanged(id)
    }

    // MARK: Backup

    /// The transcript exactly as it is stored, so a backup and its restore hash the same.
    func transcriptData(_ id: String) -> Data? {
        transcriptURL(id).flatMap { try? Data(contentsOf: $0) }
    }

    /// A nil upload removes the remote transcript. Only a missing file means
    /// the user has no transcript, never a read error or a damaged local copy.
    func transcriptForBackup(_ id: String) throws -> Data? {
        guard let url = transcriptURL(id) else { throw RecordingBackupError.unreadableTranscript }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { return nil }
        catch { throw RecordingBackupError.unreadableTranscript }
        guard PodcastTranscript.parse(data: data, episodeID: id) != nil else { throw RecordingBackupError.unreadableTranscript }
        return data
    }

    func transcriptHash(_ id: String) -> String? {
        let version = transcriptRevision(id)
        if let cached = transcriptHashes[id], cached.revision == version { return cached.hash }
        let hash = transcriptData(id).map(RecordingBackupCoding.hash)
        transcriptHashes[id] = (version, hash)
        return hash
    }

    func backupMeta(_ id: String) -> RecordingBackupMeta? {
        episodes.first { $0.id == id }.map {
            RecordingBackupMeta(id: $0.id, title: $0.title, addedAt: $0.addedAt, durationSeconds: $0.durationSeconds, fileExtension: $0.fileExtension)
        }
    }

    /// Installs a recording fetched from a backup under the id it was backed up with, so the
    /// same recording is recognised on every device. `staged` is moved into the library.
    @discardableResult func restore(_ meta: RecordingBackupMeta, audio staged: URL, transcript: Data?) throws -> LocalPodcastEpisode {
        guard !writesBlocked, meta.isUsable, !episodes.contains(where: { $0.id == meta.id }),
              let directory = directory(meta.id) else { throw LocalPodcastError.storage }
        // A missing index entry does not mean there is no local copy. Only clean up a
        // directory that this restore created, never an unindexed recording.
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch { throw LocalPodcastError.storage }
        do {
            try FileManager.default.moveItem(at: staged, to: directory.appendingPathComponent("audio." + meta.fileExtension))
            // An unreadable transcript is left out; the recording can be transcribed again.
            if let transcript, PodcastTranscript.parse(data: transcript, episodeID: meta.id) != nil, let url = transcriptURL(meta.id) {
                try transcript.write(to: url, options: .atomic)
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw LocalPodcastError.storage
        }
        let episode = LocalPodcastEpisode(id: meta.id, title: PodcastRules.display(meta.title) ?? "Recording", addedAt: meta.addedAt,
                                          durationSeconds: meta.durationSeconds, fileExtension: meta.fileExtension)
        episodes.append(episode)
        episodes.sort { $0.addedAt > $1.addedAt }
        do { try saveIndex() } catch {
            episodes.removeAll { $0.id == meta.id }
            try? FileManager.default.removeItem(at: directory)
            throw LocalPodcastError.storage
        }
        transcriptChanged(meta.id)
        return episode
    }

    /// Replaces this device's title and transcript with the backup's. A backup without a
    /// transcript leaves the one on this device alone.
    func applyBackup(_ meta: RecordingBackupMeta, transcript: Data?) throws {
        guard !writesBlocked, meta.isUsable, let index = episodes.firstIndex(where: { $0.id == meta.id }) else { throw LocalPodcastError.storage }
        let validatedTranscript: (url: URL, data: Data, document: PodcastTranscript)?
        if let transcript {
            guard let document = PodcastTranscript.parse(data: transcript, episodeID: meta.id), let url = transcriptURL(meta.id) else {
                throw LocalPodcastError.storage
            }
            validatedTranscript = (url, transcript, document)
        } else {
            validatedTranscript = nil
        }
        let previousTitle = episodes[index].title
        if let title = PodcastRules.display(meta.title) { episodes[index].title = title }
        do {
            try saveIndex()
            if let validatedTranscript {
                try validatedTranscript.data.write(to: validatedTranscript.url, options: .atomic)
                transcriptPlayback?.setStudyTranscript(validatedTranscript.document)
            }
        } catch {
            episodes[index].title = previousTitle
            try? saveIndex()
            throw LocalPodcastError.storage
        }
        if validatedTranscript != nil { transcriptChanged(meta.id) } else { revision += 1 }
    }

    // MARK: PodcastMediaLibrary

    var enabled: Bool { true }
    var account: String? { Self.deviceAccount }
    func mediaChanged() { transcriptHashes.removeAll(); revision += 1 }
    /// A local episode has one recording; there is no separately generated lesson.
    func audioURL(account: String, id: String, original: Bool) -> URL? {
        account == Self.deviceAccount ? audioURL(id) : nil
    }
    func hasMedia(_ id: String, original: Bool) -> Bool {
        _ = revision
        guard let url = audioURL(id) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }
    func transcript(_ id: String) -> PodcastTranscript? {
        guard let url = transcriptURL(id), let data = try? Data(contentsOf: url) else { return nil }
        return PodcastTranscript.parse(data: data, episodeID: id)
    }
    private var positions: [String: Double] {
        get {
            if let cachedPositions { return cachedPositions }
            do {
                let data = try Data(contentsOf: positionsURL)
                let loaded = try JSONDecoder().decode([String: Double].self, from: data)
                cachedPositions = loaded
                return loaded
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                cachedPositions = [:]
                return [:]
            } catch {
                // Do not cache an empty map over an unreadable positions file.
                positionsBlocked = true
                return [:]
            }
        }
        set {
            guard !positionsBlocked else { return }
            cachedPositions = newValue
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(newValue) { try? data.write(to: positionsURL, options: .atomic) }
        }
    }
    func position(account: String, id: String, original: Bool) -> Double { positions[id] ?? 0 }
    func savePosition(_ value: Double, account: String, id: String, original: Bool) {
        guard value.isFinite, value >= 0, episodes.contains(where: { $0.id == id }) else { return }
        var rows = positions; rows[id] = value; positions = rows
    }
    func missingMediaMessage(original: Bool) -> String { "This recording is no longer on the device. Add it again." }
}
