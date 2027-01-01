//
//  VideoLibraryStore.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import AVFoundation
import Foundation
import Observation
import UIKit
import ViewerCore
import VLCKit

nonisolated struct LocalMovie: Codable, Identifiable, Sendable {
    let id: String
    var title: String
    var bookmark: Data
    var localVideoFile: String?
    var subtitleFile: String?
    var subtitleName: String?
    var grammarRevision: VideoGrammarCache.Revision?
    var addedAt: Date
    var show: String?
    var season: Int?
    var episode: Int?
    var isExternal: Bool { localVideoFile == nil && !bookmark.isEmpty }
}

extension MovieState {
    /// A manually finished video and a played-through video restart the same way.
    var isWatched: Bool { position.value > 0 && VideoProgress.resumeTime(self) == 0 }
}

/// An on-demand index of saved model responses. Separate from SRT imports so a
/// cached reply never creates an import conflict or gets uploaded as an SRT.
nonisolated struct VideoTranslationCache: Sendable {
    private nonisolated struct Key: Hashable, Sendable {
        let movieID: String
        let subtitleHash: String
        let cueID: String
    }

    private var byCue: [Key: [TranslationEntry]] = [:]
    var isEmpty: Bool { byCue.isEmpty }

    init() {}

    @concurrent static func load(_ records: [String: TranslationEntry], movieID: String?) async throws -> Self {
        var cache = Self()
        for entry in records.values {
            try Task.checkCancellation()
            guard entry.model != PretranslatedSRT.model, movieID == nil || movieID == entry.movieID,
                  !entry.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let key = Key(movieID: entry.movieID, subtitleHash: entry.subtitleHash, cueID: entry.cueID)
            cache.byCue[key, default: []].append(entry)
        }
        return cache
    }

    func responses(movieID: String, track: SubtitleTrack, cue: SubtitleCue,
                   local: TranslationEntry? = nil) -> [TranslationEntry] {
        let key = Key(movieID: movieID, subtitleHash: track.fingerprint, cueID: cue.id)
        var responses = byCue[key] ?? []
        if let local, !responses.contains(where: { $0.id == local.id }) { responses.append(local) }
        guard responses.count > 1 else { return responses }
        // Multiple prompts may have the same save time. Keep the choice stable after restart.
        return responses.sorted { $0.createdAt == $1.createdAt ? $0.id > $1.id : $0.createdAt > $1.createdAt }
    }
}

/// Videos, their subtitles and their saved state live in one folder of the app's own storage.
nonisolated enum VideoFiles {
    static func directory() throws -> URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HoshiVideo", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

/// Resolve duplicate episode names by folder before processing a multi-file selection.
/// Keep the file provider's original URLs for reading. Directory listings lack their grants.
private struct BatchSubtitleFolders {
    private var siblings = [URL: String]()
    private var rejectedPaths = Set<String>()
    private(set) var reserved = Set<URL>()
    private(set) var problems = [String]()

    init(videos: Set<URL>, titles: [String], subtitles: [URL]) {
        guard videos.count > 1, !subtitles.isEmpty else { return }
        let repeated = Dictionary(grouping: videos) { $0.deletingPathExtension().lastPathComponent.lowercased() }
            .filter { $0.value.count > 1 }
        guard !repeated.isEmpty else { return }
        for file in subtitles {
            // Include existing library titles so “01 - Special” wins over “01”.
            let stem = SubtitleSelection.isTranslationSidecar(file)
                ? repeated.keys.first { SubtitleSelection.translationSidecar(for: $0, files: [file]) != nil }
                : SubtitleSelection.assignments(movieStems: titles, files: [file]).keys.first?.lowercased()
            guard let stem, let matches = repeated[stem] else { continue }
            reserved.insert(file)
            let folder = file.deletingLastPathComponent().standardizedFileURL.path
            if matches.filter({ $0.deletingLastPathComponent().standardizedFileURL.path == folder }).count == 1 {
                siblings[file] = folder
            } else {
                rejectedPaths.insert(file.standardizedFileURL.path)
                problems.append("“\(file.lastPathComponent)” matches multiple videos. Select the video and subtitle file together.")
            }
        }
    }

    func selected(_ urls: [URL], in folder: URL) -> [URL] {
        guard !reserved.isEmpty else { return urls }
        let path = folder.standardizedFileURL.path
        return urls.filter { !reserved.contains($0) || siblings[$0] == path }
    }

    func listed(_ urls: [URL]) -> [URL] {
        guard !rejectedPaths.isEmpty else { return urls }
        return urls.filter { !rejectedPaths.contains($0.standardizedFileURL.path) }
    }
}

@MainActor @Observable
final class VideoLibraryStore {
    private static let pendingPositionsKey = "videoHasPendingPositions"
    private static var loaded: VideoLibraryStore?
    static let shared: VideoLibraryStore = {
        let library = VideoLibraryStore(progressSync: VideoProgressSync(iCloud: ICloudVideoPositions(defaults: .standard), connection: {
            HttpSyncSettingsStore.shared.currentConfig()
        }))
        loaded = library
        return library
    }()

    /// Avoid eagerly loading translations on a bookshelf poll. A checkpoint
    /// awaiting retry after process death is the only reason to wake a cold library.
    static var existing: VideoLibraryStore? {
        loaded ?? (UserDefaults.standard.bool(forKey: pendingPositionsKey) ? shared : nil)
    }
    struct PlaybackRequest: Identifiable {
        let id = UUID()
        let movie: LocalMovie
    }
    /// Transient handoff from file opens to the single library/player window.
    var requestedPlayback: PlaybackRequest?
    /// Only a folder or multi-file import that stays in the library needs a batch prompt.
    /// A single video offers transcription in the player, next to Add subtitles.
    var pendingSubtitleOffers: [LocalMovie] = []
    private(set) var movies: [LocalMovie] = [] {
        didSet { VideoNames.learn(movies, from: .device) }
    }
    private(set) var states: [String: MovieState] = [:]
    private(set) var updatingWatched: Set<String> = []
    private(set) var translations: [String: TranslationEntry] = [:]
    private(set) var dirtyStates: Set<String> = []
    private(set) var dirtyTranslations: Set<String> = []
    /// Unreadable files retain durable intent, but cannot make progress in another immediate sync.
    var hasUploadableChanges: Bool {
        dirtyStates.contains { states[$0] != nil } || dirtyTranslations.contains { translations[$0] != nil }
    }
    var error: String? {
        didSet { if error != nil && error != oldValue { Diagnostics.record("library.error_shown", level: "error") } }
    }
    var importStatus: String?
    var onChange: (() -> Void)?
    private(set) var translationRevision = 0
    private let sidecars = VideoTranslationFiles()
    private let cancelTranscription: @MainActor (String) -> Void
    let root: URL
    let writer: String
    let videoTransfers = VideoTransfers()
    let artwork: VideoShowArtwork
    let studyMarks: StudyMarks
    let grammar: VideoGrammarCache
    let progressSync: VideoProgressSync
    let progressWriter: String
    @ObservationIgnored private(set) var progressJournal = VideoProgressJournal()
    /// Set when the saved library could not be read and could not be backed up: nothing may
    /// overwrite it until the user restarts with the problem resolved.
    private(set) var writesBlocked = false
    private var translationsLoaded = false
    private var pendingTranslationsDirectory: URL { root.appendingPathComponent("PendingTranslations") }

    /// Only explicit removals may delete copies. An unlisted Media file may still
    /// belong to a linked movie or be the only copy after library recovery.
    private struct Removal: Codable, Hashable {
        enum Folder: String, Codable { case media = "Media", subtitles = "Subtitles" }
        let folder: Folder
        let name: String

        var ownedID: String? {
            guard name == (name as NSString).lastPathComponent, !name.utf8.contains(0),
                  let separator = name.lastIndex(of: ".") else { return nil }
            // Both importers append a period even for extensionless provider files.
            let stem = String(name[..<separator])
            return PodcastRules.validID(stem) ? stem : nil
        }
    }
    @ObservationIgnored private var pendingRemovals = Set<Removal>()

    private struct Snapshot: Codable {
        static let currentVersion = 1
        var version: Int? = Snapshot.currentVersion
        var movies: [LocalMovie]
        var states: [String: MovieState]
        var dirtyStates: Set<String>
        var dirtyTranslations: Set<String>
        var progress: VideoProgressJournal?
        var pendingRemovals: Set<Removal>?
    }
    /// Recovers whatever still decodes from a library written by another build or damaged on disk.
    private struct LenientSnapshot: Decodable {
        var movies: [Lossy<LocalMovie>]?
        var states: [String: Lossy<MovieState>]?
        var dirtyStates: Set<String>?
        var dirtyTranslations: Set<String>?
        var progress: Lossy<VideoProgressJournal>?
    }

    init(directory: URL? = nil, defaults: UserDefaults = .standard,
         progressSync: VideoProgressSync = VideoProgressSync(),
         cancelTranscription: @escaping @MainActor (String) -> Void = { LocalPodcastTranscriptions.shared.cancelVideo($0) }) {
        self.cancelTranscription = cancelTranscription
        self.progressSync = progressSync
        Diagnostics.record("library.load_started")
        defer { Diagnostics.record("library.load_finished", ["movies": .count(movies.count), "translations": .count(translations.count), "writes_blocked": .flag(writesBlocked)]) }
        let durableRoot = directory ?? (try? VideoFiles.directory())
        root = durableRoot ?? FileManager.default.temporaryDirectory.appendingPathComponent("HoshiVideo")
        artwork = VideoShowArtwork(root: root)
        studyMarks = StudyMarks(root: durableRoot)
        grammar = directory == nil ? .shared : VideoGrammarCache(root: root)
        writer = defaults.string(forKey: VideoDefaults.writerKey) ?? UUID().uuidString
        // A restored backup can contain another device's writer. Keep each device's key distinct.
        progressWriter = String(ContentHash.text(writer + (UIDevice.current.identifierForVendor?.uuidString ?? "")).prefix(32))
        defaults.set(writer, forKey: VideoDefaults.writerKey)
        loadLibrary()
        let directory = root.appendingPathComponent("Translations")
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" } }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { files = [] }
        catch {
            writesBlocked = true
            self.error = "Could not read saved translations, so nothing will be saved until restart: \(error.localizedDescription)"
            return
        }
        for file in files {
            do {
                let entry = try JSONDecoder().decode(TranslationEntry.self, from: Data(contentsOf: file))
                translations[entry.id] = entry
            } catch { Diagnostics.failure("library.operation_failed", error); self.error = "A saved translation could not be read: \(file.lastPathComponent)" }
        }
        // A translation can reach disk before the index write fails or the process stops.
        // Its write-ahead marker preserves upload intent independently of library.json.
        let pending: [URL]
        do { pending = try pendingTranslationMarkers() }
        catch {
            writesBlocked = true
            self.error = "Could not read pending translation uploads, so nothing will be saved until restart: \(error.localizedDescription)"
            return
        }
        let previousDirty = dirtyTranslations
        dirtyTranslations.formUnion(pending.map { $0.deletingPathExtension().lastPathComponent })
        // A temporarily unreadable entry must retain index-only upload intent too.
        dirtyTranslations.formIntersection(Set(files.map { $0.deletingPathExtension().lastPathComponent }).union(translations.keys))
        translationsLoaded = true
        // Only a fully decoded index provides cleanup intent. Wait for the
        // remaining startup reads so a read-only session leaves all files alone.
        guard !writesBlocked else { return }
        sweepAbandonedImports()
        let replaying = !pendingRemovals.isEmpty
        for removal in pendingRemovals {
            do { try finishRemoval(removal) }
            catch {
                Diagnostics.failure("library.operation_failed", error)
                if self.error == nil { self.error = "Could not finish removing a saved file. Seiun will retry on restart." }
            }
        }
        if replaying || previousDirty != dirtyTranslations || !pending.isEmpty { persist() }
    }

    private func loadLibrary() {
        let file = root.appendingPathComponent("library.json")
        // No index but content-hashed copies in Media/: rebuild the library from them.
        guard FileManager.default.fileExists(atPath: file.path) else { rescueOrphanedMedia(); if !movies.isEmpty { persist() }; return }
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch {
            writesBlocked = true
            self.error = "Could not read the saved library, so nothing will be saved until the app is restarted: \(error.localizedDescription)"
            return
        }
        do {
            let stored = try JSONDecoder().decode(Snapshot.self, from: data)
            movies = stored.movies; states = stored.states
            progressJournal = stored.progress ?? VideoProgressJournal()
            pendingRemovals = stored.pendingRemovals ?? []
            dirtyStates = stored.dirtyStates; dirtyTranslations = stored.dirtyTranslations
            // Older recovery code persisted valid snapshots with retained movies but no state.
            if restoreMissingMovieStates() { persist() }
            return
        } catch {
            // Never overwrite a library this build cannot read: keep the original beside it,
            // then continue with every record that still decodes.
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let backup = root.appendingPathComponent("library.unreadable-\(stamp)-\(UUID().uuidString.prefix(8)).json")
            do { try FileManager.default.copyItem(at: file, to: backup) }
            catch {
                writesBlocked = true
                self.error = "The saved library could not be read or backed up, so nothing will be saved until the app is restarted: \(error.localizedDescription)"
                return
            }
            if let partial = try? JSONDecoder().decode(LenientSnapshot.self, from: data) {
                movies = partial.movies?.compactMap(\.value) ?? []
                states = (partial.states ?? [:]).compactMapValues(\.value)
                progressJournal = partial.progress?.value ?? VideoProgressJournal()
                dirtyStates = partial.dirtyStates ?? []; dirtyTranslations = partial.dirtyTranslations ?? []
            }
            rescueOrphanedMedia()
            // A dirty id whose record was dropped can never be uploaded and would reschedule sync forever.
            dirtyStates.formIntersection(states.keys)
            // Write the recovered snapshot now, so later launches read it instead of failing again.
            persist()
            self.error = "Part of the saved library could not be read by this version. The original was kept as \(backup.lastPathComponent); \(movies.count) videos were recovered."
        }
    }

    /// Only consider direct children of the real library directory. Skip
    /// directories and links even if their names look like imported files.
    private func libraryFiles(in directory: URL, matching accepts: (URL) -> Bool) -> [URL] {
        guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return [] }
        return files.filter { file in
            guard accepts(file),
                  let info = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]) else { return false }
            return info.isSymbolicLink == false && info.isRegularFile == true
        }
    }

    /// Imported copies are named by content hash, so a lost index can be rebuilt from `Media/`
    /// and re-linked to synced state and already-attached subtitles.
    private func rescueOrphanedMedia() {
        let media = root.appendingPathComponent("Media"), subtitles = root.appendingPathComponent("Subtitles")
        var known = Set(movies.map(\.id))
        let files = libraryFiles(in: media) {
            Removal(folder: .media, name: $0.lastPathComponent).ownedID != nil
        }
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            // A movie re-imported with another container keeps one entry per content hash.
            guard let id = Removal(folder: .media, name: file.lastPathComponent).ownedID,
                  known.insert(id).inserted else { continue }
            let title = states[id]?.title ?? "Recovered video \(id.prefix(8))"
            movies.append(LocalMovie(id: id, title: title, bookmark: Data(), localVideoFile: file.lastPathComponent, addedAt: Date()))
        }
        restoreMissingMovieStates()
        let attached = libraryFiles(in: subtitles) {
            Removal(folder: .subtitles, name: $0.lastPathComponent).ownedID != nil
        }.map(\.lastPathComponent)
        for index in movies.indices where movies[index].subtitleFile == nil {
            let hash = states[movies[index].id]?.subtitleHash.value ?? ""
            if !hash.isEmpty, let name = attached.first(where: { $0.hasPrefix(hash + ".") }) {
                movies[index].subtitleFile = name; movies[index].subtitleName = name
            }
        }
    }

    @discardableResult private func restoreMissingMovieStates() -> Bool {
        let previousCount = states.count
        for movie in movies where states[movie.id] == nil {
            states[movie.id] = MovieState(id: movie.id, title: movie.title)
            dirtyStates.insert(movie.id)
        }
        return states.count != previousCount
    }

    /// A copy interrupted by a crash leaves a staging file that no import will ever finish.
    private func sweepAbandonedImports() {
        let media = root.appendingPathComponent("Media")
        let interrupted = libraryFiles(in: media) {
            $0.pathExtension == "importing" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil
        }
        for file in interrupted {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func state(for movie: LocalMovie) -> MovieState {
        let state = states[movie.id] ?? MovieState(id: movie.id, title: movie.title)
        return scoped(state, account: progressSync.config?.account)
    }

    /// Project the active library before network access, including the list and
    /// a paused player restored while offline. An empty library starts at zero.
    private func scoped(_ stored: MovieState, account: String?) -> MovieState {
        guard let account, let owner = progressJournal.owners[stored.id], owner != account else { return stored }
        var state = stored
        if let point = progressJournal.position(stored.id, account: account) {
            point.apply(to: &state)
        } else {
            state.position = Versioned(0, writer: "book-sync")
        }
        return state
    }

    /// A playback checkpoint and its upload intent must hit disk together.
    func savePosition(_ time: Double, duration: Double, id: String, now: Date = Date(), sessionAccount: String? = nil) {
        if stagePosition(time, duration: duration, id: id, now: now, sessionAccount: sessionAccount) {
            persist()
        }
    }

    private func stagePosition(_ time: Double, duration: Double, id: String, now: Date, sessionAccount: String?) -> Bool {
        guard let stored = states[id], !writesBlocked else { return false }
        let account = sessionAccount ?? progressSync.config?.account ?? progressJournal.owners[id]
        var state = scoped(stored, account: account)
        var date = now
        if let previous = VideoProgress.saved(state) {
            date = max(date, Date(timeIntervalSince1970: Double(previous.updatedAtMs + 1) / 1000))
        }
        state.position = Versioned(time, date: date, writer: writer)
        if duration > 0 { state.duration = Versioned(duration, date: date, writer: writer) }
        guard let point = VideoProgress.saved(state) else { return false }
        if let account {
            progressJournal.activate(account, id: id, replacing: stored)
            progressJournal.pending[account, default: [:]][id] = point
        }
        states[id] = state
        return true
    }

    /// This is a playback position edit, never a viewing session. Use the same
    /// checkpoint as reaching the end or seeking back to the beginning.
    func setWatched(_ watched: Bool, for movie: LocalMovie) async {
        let id = movie.id
        let account = progressSync.config?.account
        let before = state(for: movie)
        guard !writesBlocked, watched != before.isWatched,
              movies.contains(where: { $0.id == id && $0.addedAt == movie.addedAt }),
              updatingWatched.insert(id).inserted else { return }
        defer { updatingWatched.remove(id) }
        var duration = before.duration.value
        if watched && duration <= 0 {
            // A never-opened import has no duration yet. Never manufacture one
            // or start the player just to obtain it.
            do { duration = try await Self.mediaDuration(for: movie, root: root) }
            catch {
                if !Task.isCancelled { self.error = "Could not read the video length. Check that the file is available and try again." }
                return
            }
        }
        // A drive, sync or playback request can complete during the metadata read.
        guard !Task.isCancelled, progressSync.config?.account == account,
              movies.contains(where: { $0.id == id && $0.addedAt == movie.addedAt &&
                  $0.localVideoFile == movie.localVideoFile && $0.bookmark == movie.bookmark }),
              state(for: movie).position == before.position, let old = states[id] else { return }
        let journal = progressJournal
        guard stagePosition(watched ? duration : 0, duration: duration, id: id, now: Date(), sessionAccount: account) else {
            error = "Could not update this video’s progress."
            return
        }
        do { try writeSnapshot() }
        catch {
            states[id] = old
            progressJournal = journal
            self.error = "Could not save your library: \(error.localizedDescription)"
            return
        }
        progressSync.flush(self, id: id)
    }

    @concurrent private static func mediaDuration(for movie: LocalMovie, root: URL) async throws -> Double {
        let url = try movie.localVideoFile.map { root.appendingPathComponent("Media").appendingPathComponent($0) }
            ?? MediaImporter.resolveBookmark(movie.bookmark).url
        let scoped = movie.isExternal && url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if movie.isExternal, try ContentHash.movie(at: url) != movie.id { throw CocoaError(.fileReadUnknown) }
        let asset = AVURLAsset(url: url)
        if let length = try? await asset.load(.duration).seconds, length.isFinite, length > 0 { return length }

        // MKV and other VLC-only containers. Parse metadata locally without
        // fetching artwork, opening a playback session or activating audio.
        try Task.checkCancellation()
        guard let media = VLCMedia(url: url) else { throw CocoaError(.fileReadUnknown) }
        let parser = VLCMediaParser.shared()
        guard parser.queue(media, options: .parse) == 0 else { throw CocoaError(.fileReadCorruptFile) }
        defer { parser.cancelParsing(for: media) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while media.parsedStatus == .pending || media.parsedStatus == .none {
            guard ContinuousClock.now < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard media.parsedStatus == .done, media.length.intValue > 0 else { throw CocoaError(.fileReadUnknown) }
        return Double(media.length.intValue) / 1000
    }

    /// Re-read local state after network awaits. A remote edit updates only the two playback fields.
    func mergeProgress(_ remote: VideoProgress?, id: String, account: String) throws {
        guard let stored = states[id], !writesBlocked else { return }
        let owner = progressJournal.owners[id]
        var state = scoped(stored, account: account)
        let local = VideoProgress.saved(state)
        let remote = remote.flatMap { $0.valid() ? $0 : nil }
        if let remote, local.map({ $0 < remote }) ?? true {
            remote.apply(to: &state)
            progressJournal.pending[account]?[id] = nil
        } else if let local, local == remote, progressJournal.pending[account]?[id] == local {
            progressJournal.pending[account]?[id] = nil
        } else if owner != account, let local {
            // Adopt pre-sync positions once, with the original playback date.
            if owner == nil && local != remote { progressJournal.pending[account, default: [:]][id] = local }
        } else { return }
        progressJournal.activate(account, id: id, replacing: stored)
        states[id] = state
        try persistForSync()
    }

    func positionForCloud(_ id: String, book: String?) -> VideoProgress? {
        states[id].flatMap { VideoProgress.saved(scoped($0, account: book)) }
    }

    /// Use the same edit clock for both providers. A later rewind beats a
    /// higher position. Re-read every point after network waits, preserving
    /// local playback changes. Write once per batch, never touch player time.
    func mergeCloudPositions(_ updates: [String: VideoProgress], book: String?) throws {
        guard !writesBlocked, !updates.isEmpty, book == progressSync.config?.account else { return }
        let previous = states, journal = progressJournal
        var changed: [String] = []
        for (id, point) in updates {
            guard let stored = states[id], point.valid(),
                  positionForCloud(id, book: book).map({ $0 < point }) ?? true else { continue }
            var state = scoped(stored, account: book)
            point.apply(to: &state)
            if let owner = book ?? progressJournal.owners[id] {
                progressJournal.activate(owner, id: id, replacing: stored)
                progressJournal.pending[owner, default: [:]][id] = point
            }
            states[id] = state
            changed.append(id)
        }
        guard !changed.isEmpty else { return }
        do { try writeSnapshot() }
        catch {
            states = previous
            progressJournal = journal
            throw error
        }
        // A restore can touch a hundred movies at once. Keep the Book
        // Sync queue serial and leave failures in the existing journal.
        if let book {
            Task {
                for id in changed {
                    guard progressSync.config?.account == book else { return }
                    await progressSync.flush(self, id: id, includeCloud: false)?.value
                    if progressJournal.pending[book]?[id] != nil { return }
                }
            }
        }
    }

    func acknowledgeProgress(_ point: VideoProgress, id: String, account: String) throws {
        guard progressJournal.pending[account]?[id] == point else { return }
        progressJournal.pending[account]?[id] = nil
        do { try persistForSync() }
        catch { progressJournal.pending[account, default: [:]][id] = point; throw error }
    }

    func update(_ id: String, notifySync: Bool = true, _ body: (inout MovieState) -> Void) {
        guard var state = states[id] else { return }
        body(&state); states[id] = state
        dirtyStates.insert(id); persist(); if notifySync { onChange?() }
    }

    func stamp<T>(_ value: T) -> Versioned<T> where T: Codable & Sendable { Versioned(value, date: Date(), writer: writer) }
    /// A value the app chose on its own; any person's stamp on any device outranks it.
    func stampAutomatic<T>(_ value: T) -> Versioned<T> where T: Codable & Sendable { Versioned(value, date: MovieState.automaticChoiceDate, writer: writer) }

    func save(_ entry: TranslationEntry, fromCloud: Bool = false) throws {
        guard try write(entry, fromCloud: fromCloud) else { return }
        // Cloud records never change the snapshot; a local save must record its dirty flag durably.
        if !fromCloud { try persistForSync(); onChange?() }
    }

    /// One snapshot write for a whole import instead of one per line.
    func save(contentsOf entries: [TranslationEntry]) throws {
        var changed = false
        var failure: Error?
        do {
            for entry in entries { if try write(entry, fromCloud: false) { changed = true } }
        } catch { failure = error }
        // Preserve partial successful writes too, but never report a failed index save as success.
        if changed {
            do { try persistForSync() } catch { if failure == nil { failure = error } }
            onChange?()
        }
        if let failure { throw failure }
    }

    /// Returns false when the saved copy already outranks `proposed`.
    private func write(_ proposed: TranslationEntry, fromCloud: Bool) throws -> Bool {
        guard !writesBlocked else { throw CocoaError(.fileWriteNoPermission) }
        var entry = proposed
        if let existing = translations[entry.id] {
            // The same text again (a re-opened sidecar, a repeated import) needs no rewrite or upload.
            // Cloud acknowledgements compare the complete revision, including its timestamp.
            // Accept newer cloud revisions even when their text is unchanged.
            if !fromCloud && existing.translation == entry.translation && existing.japanese == entry.japanese && existing.promptHash == entry.promptHash && existing.model == entry.model { return false }
            if existing.createdAt >= entry.createdAt {
                // An older cloud copy loses; a local re-import must win even under clock skew.
                guard !fromCloud else { return false }
                entry = entry.renewed(after: existing.createdAt)
            }
        }
        let directory = root.appendingPathComponent("Translations")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fromCloud {
            try FileManager.default.createDirectory(at: pendingTranslationsDirectory, withIntermediateDirectories: true)
            try Data().write(to: pendingTranslationsDirectory.appendingPathComponent(entry.id + ".pending"), options: .atomic)
        }
        try JSONEncoder().encode(entry).write(to: directory.appendingPathComponent(entry.id + ".json"), options: .atomic)
        translations[entry.id] = entry
        translationRevision &+= 1
        if !fromCloud { dirtyTranslations.insert(entry.id) }
        return true
    }

    func merge(_ state: MovieState) throws {
        states[state.id] = states[state.id]?.merged(with: state) ?? state
        try persistForSync()
    }

    /// Clear only a revision that is still the one successfully uploaded.
    func acknowledged(state: MovieState) throws {
        if states[state.id] == state {
            dirtyStates.remove(state.id)
            do { try persistForSync() }
            catch { dirtyStates.insert(state.id); throw error }
        }
    }
    func acknowledged(entry: TranslationEntry) throws {
        if translations[entry.id] == entry {
            dirtyTranslations.remove(entry.id)
            do { try persistForSync() }
            catch { dirtyTranslations.insert(entry.id); throw error }
        }
    }

    @ObservationIgnored private let welcome = WelcomeInstall()

    func addWelcomeIfNeeded(_ urls: [URL]?) async {
        guard !writesBlocked, let urls else { return }
        await welcome.once(in: root) {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: work) }
            let staged = try await BundledMedia.stageVideo(urls, in: work)
            let id = staged.entry.id
            if let index = movies.firstIndex(where: { $0.id == id }) {
                // Preserve the reader's track, notes and playback position on upgrade.
                if movies[index].title == "Seiun Sample" {
                    movies[index].title = BundledMedia.title
                    states[id]?.title = BundledMedia.title
                    try writeSnapshot()
                }
            } else if states[id] == nil {
                // Removing an earlier, manually added copy leaves its state behind.
                let asset = AVURLAsset(url: staged.video)
                let duration = try await asset.load(.duration).seconds
                guard duration.isFinite, duration > 0 else { throw VideoTransferError.invalid }
                try await install(staged, duration: duration, isCurrent: { true })
            }
        }
    }

    private var queuedImports: [(urls: [URL], openForPlayback: Bool, storage: VideoStorage, translation: URL?, completion: CheckedContinuation<LocalMovie?, Never>)] = []
    private var activeImportURLs: [URL] = []
    private var drainingImports = false

    func hasQueuedImport(for url: URL) -> Bool {
        let target = url.standardizedFileURL.resolvingSymlinksInPath()
        if activeImportURLs.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath() == target }) {
            return true
        }
        return queuedImports.contains { request in
            request.urls.contains { $0.standardizedFileURL.resolvingSymlinksInPath() == target }
        }
    }
    /// Returns the one video the open resolved to, so the caller can start playing it; nil when an
    /// open produced no video or several (a folder of episodes stays in the grid).
    @discardableResult func importURLs(_ urls: [URL], openForPlayback: Bool = false, storage: VideoStorage = .copy, translation: URL? = nil) async -> LocalMovie? {
        Diagnostics.record("import.queued", ["files": .count(urls.count), "autoplay": .flag(openForPlayback), "external": .flag(storage == .external), "queue_depth": .count(queuedImports.count)])
        // Each caller waits for its own result, including a file-picker open queued behind Finder.
        return await withCheckedContinuation { completion in
            queuedImports.append((urls, openForPlayback, storage, translation, completion))
            guard !drainingImports else { return }
            drainingImports = true
            Task {
                while !queuedImports.isEmpty {
                    let request = queuedImports.removeFirst()
                    activeImportURLs = request.urls
                    let previousIDs = Set(movies.map(\.id))
                    let movie = await performImportURLs(request.urls, storage: request.storage, translation: request.translation)
                    activeImportURLs = []
                    if request.openForPlayback, movie == nil, error == nil, #available(iOS 26, *) {
                        pendingSubtitleOffers += movies.filter { !previousIDs.contains($0.id) && $0.subtitleFile == nil }
                    }
                    // Publish within the FIFO drain so queued open events cannot select an older
                    // result after a newer import. Use current metadata after subtitle attachment.
                    if request.openForPlayback, let movie,
                       let current = movies.first(where: { $0.id == movie.id }) {
                        Diagnostics.record("import.playback_requested", ["movie": .id(current.id)])
                        requestedPlayback = PlaybackRequest(movie: current)
                    }
                    request.completion.resume(returning: movie)
                }
                drainingImports = false
            }
        }
    }

    /// Imports a file the system handed over and plays it. The copy iOS left in `Documents/Inbox` can be
    /// the only one there is, so it goes only once the library holds the file.
    func openReceivedFile(_ url: URL, documentsDirectory: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first) async {
        let movie = await importURLs([url], openForPlayback: true)
        // `error` can belong to an earlier file, and a video is in the library even if its subtitles failed.
        if movie != nil, !hasQueuedImport(for: url) {
            VideoOpenedFile.removeInboxCopy(url, documentsDirectory: documentsDirectory)
        }
    }

    private func performImportURLs(_ selection: [URL], storage: VideoStorage, translation: URL?) async -> LocalMovie? {
        let started = ProcessInfo.processInfo.systemUptime
        Diagnostics.record("import.started", ["count": .count(selection.count), "external": .flag(storage == .external)])
        importStatus = "Opening files…"
        defer {
            importStatus = nil
            Diagnostics.record("import.finished", ["elapsed": .number(ProcessInfo.processInfo.systemUptime - started), "error_present": .flag(error != nil), "movies": .count(movies.count)])
        }
        let subtitleExtensions = SubtitleSelection.extensions
        var handledMovies: Set<String> = []
        // Every URL the user chose is security-scoped: hold all of their grants for the whole
        // import (folder grants must outlive the loop so sidecars found inside still open), and
        // only probe readability while they are active.
        let granted = selection.filter { $0.startAccessingSecurityScopedResource() }
        Diagnostics.record("import.grants_acquired", ["selected": .count(selection.count), "granted": .count(granted.count)])
        defer { granted.forEach { $0.stopAccessingSecurityScopedResource() } }
        let files = VideoOpenedFile.Selection(selection)
        let urls = files.urls, selectedVideos = files.videos, subtitles = files.subtitles
        guard !urls.isEmpty else {
            if !selection.isEmpty { error = "Choose a video, a folder of videos, or subtitles in SRT, ASS, SSA or WebVTT format." }
            return nil
        }
        // A single movie + one Japanese track + one translation is an explicit choice.
        // File providers can rename the three downloads independently. Never let a
        // better-ranked sibling or an older library title steal one of these selections.
        if urls.count == 3, subtitles.count == 2,
           let video = selectedVideos.first,
           let translated = translation ?? subtitles.first(where: SubtitleSelection.isTranslationSidecar),
           subtitles.contains(translated),
           let japanese = subtitles.first(where: { $0 != translated && !SubtitleSelection.isTranslationSidecar($0) }) {
            do {
                // Reject a mismatched selection before it can replace an existing track or
                // trigger a large video copy. Both reads run away from the main actor.
                try await Task.detached(priority: .userInitiated) {
                    let track = try SubtitleTrack(data: MediaImporter.subtitle(japanese), filename: japanese.lastPathComponent)
                    _ = try PretranslatedSRT.parse(MediaImporter.subtitle(translated), source: track)
                }.value
                importStatus = "Opening \(video.lastPathComponent)…"
                let movie = try await importVideo(video, storage: storage)
                try await attachSubtitle(japanese, to: movie.id)
                importStatus = "Importing translations for \(movie.title)…"
                try await importTranslations(translated, for: movie)
                return movies.first(where: { $0.id == movie.id })
            } catch {
                self.error = error.localizedDescription
                return nil
            }
        }
        // A single selected companion belongs only to the selected video, even when a
        // provider renamed the files or another movie in the library has the same stem.
        let companion = urls.count == 2 && subtitles.count == 1 && !selectedVideos.isEmpty
            ? subtitles.first : nil
        let selectedTranslation = companion.flatMap { SubtitleSelection.isTranslationSidecar($0) ? $0 : nil }
        let selectedJapanese = selectedTranslation == nil ? companion : nil
        // Translation sidecars opened with a video, folder, or on their own are imported once the
        // movie has its Japanese track; `SubtitleSelection` never treats them as that track.
        // A sidecar the user selected always wins over one merely found next to the video.
        var sidecars: [(movieID: String, url: URL)] = []
        var opened: [LocalMovie] = []
        // Collect folder listings once so matching never depends on picker order.
        var inputs: [(url: URL, children: [URL]?)] = []
        var batchVideos = Set(selectedVideos)
        for url in urls where !subtitleExtensions.contains(url.pathExtension.lowercased()) {
            do {
                if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                    inputs.append((url, children))
                    batchVideos.formUnion(children.filter(VideoOpenedFile.isVideo))
                } else {
                    inputs.append((url, nil))
                }
            } catch { Diagnostics.failure("library.operation_failed", error); self.error = "\(url.lastPathComponent): \(error.localizedDescription)" }
        }
        let selectedStems = batchVideos.map { $0.deletingPathExtension().lastPathComponent }
        let folders = BatchSubtitleFolders(videos: batchVideos, titles: movies.map(\.title) + selectedStems, subtitles: subtitles)
        var reserved = folders.reserved
        var problems = folders.problems
        for (url, children) in inputs {
            do {
                let subtitles = folders.selected(subtitles, in: children == nil ? url.deletingLastPathComponent() : url)
                if let children {
                    let videos = children.filter(VideoOpenedFile.isVideo)
                    let files = SubtitleSelection.candidates(selected: subtitles, listed: folders.listed(children))
                    let stems = videos.map { $0.deletingPathExtension().lastPathComponent }
                    let selected = SubtitleSelection.assignments(movieStems: movies.map(\.title) + stems, files: files)
                    for video in videos {
                        do {
                            importStatus = "\(storage == .external ? "Linking" : "Importing") \(video.lastPathComponent)…"
                            let movie = try await importVideo(video, storage: storage)
                            handledMovies.insert(movie.id); opened.append(movie)
                            let stem = video.deletingPathExtension().lastPathComponent
                            if let sub = selected[stem] {
                                reserved.insert(sub)
                                try await attachSubtitle(sub, to: movie.id)
                            }
                            if let sidecar = SubtitleSelection.translationSidecar(for: stem, files: subtitles) ?? SubtitleSelection.translationSidecar(for: stem, files: files) { sidecars.append((movie.id, sidecar)) }
                        } catch { Diagnostics.failure("library.operation_failed", error); self.error = "\(video.lastPathComponent): \(error.localizedDescription)" }
                    }
                } else {
                    importStatus = "Opening \(url.lastPathComponent)…"
                    let movie = try await importVideo(url, storage: storage)
                    handledMovies.insert(movie.id); opened.append(movie)
                    if let selectedTranslation, movie.subtitleFile != nil {
                        // An update targets the track already in use, even if an older
                        // Japanese file next to the movie has a better name match.
                        sidecars.append((movie.id, selectedTranslation))
                        continue
                    }
                    // Files next to the video are only readable when the user selected them or opened
                    // their folder (the sandbox grants nothing for a listed sibling), so use the ones
                    // that can be read and explain the rest instead of failing the whole open.
                    let listed = folders.listed((try? FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? [])
                    // Probe only subtitle files: opening a neighbouring cloud-only video would download it.
                    let files = SubtitleSelection.candidates(selected: subtitles, listed: listed.filter { subtitleExtensions.contains($0.pathExtension.lowercased()) && Self.canRead($0) })
                    let stems = movies.map(\.title) + (urls + listed).filter(VideoOpenedFile.isVideo).map { $0.deletingPathExtension().lastPathComponent }
                    let stem = url.deletingPathExtension().lastPathComponent
                    if let sub = selectedJapanese ?? SubtitleSelection.assignments(movieStems: stems, files: files)[stem] {
                        reserved.insert(sub)
                        try await attachSubtitle(sub, to: movie.id)
                    } else if movies.first(where: { $0.id == movie.id })?.subtitleFile == nil,
                              let unreadable = SubtitleSelection.assignments(movieStems: stems, files: listed)[stem] {
                        self.error = "“\(unreadable.lastPathComponent)” is next to the video but could not be read. Select the video and its subtitle files together, or use Add a folder…; if it lives in Dropbox or iCloud, make sure it is downloaded."
                    }
                    if let sidecar = selectedTranslation ?? SubtitleSelection.translationSidecar(for: stem, files: subtitles) ?? SubtitleSelection.translationSidecar(for: stem, files: files) { sidecars.append((movie.id, sidecar)) }
                }
            } catch { Diagnostics.failure("library.operation_failed", error); self.error = "\(url.lastPathComponent): \(error.localizedDescription)" }
        }
        var attachedExisting: [LocalMovie] = []
        // A standalone "01.srt" can match episode 01 in several shows. Resolve
        // the entire selection before changing any track or importing translations.
        let candidates = companion == nil && !subtitles.isEmpty ? movies : []
        // Reimporting a renamed movie preserves its original library title. Its
        // selected filename still owns its companions, even if importing it failed.
        let assignments = SubtitleSelection.assignments(movieStems: candidates.map(\.title) + selectedStems, files: subtitles)
        reserved.formUnion(sidecars.map(\.url))
        if !candidates.isEmpty {
            for stem in Set(selectedStems) {
                if let file = assignments[stem] { reserved.insert(file) }
                if let file = SubtitleSelection.translationSidecar(for: stem, files: subtitles) { reserved.insert(file) }
            }
        }
        func standalone(_ file: URL?) -> URL? {
            guard let file, !reserved.contains(file) else { return nil }
            return file
        }
        let matches = candidates.map { movie in
            (movie, standalone(assignments[movie.title]),
             standalone(SubtitleSelection.translationSidecar(for: movie.title, files: subtitles)))
        }
        var owners: [URL: Set<String>] = [:]
        for (movie, japanese, translation) in matches {
            if let japanese { owners[japanese, default: []].insert(movie.id) }
            if let translation { owners[translation, default: []].insert(movie.id) }
        }
        var warned = Set<URL>()
        for (movie, japanese, translation) in matches where !handledMovies.contains(movie.id) {
            let ambiguous = [japanese, translation].compactMap { $0 }.filter { (owners[$0]?.count ?? 0) > 1 }
            if !ambiguous.isEmpty {
                for file in ambiguous where warned.insert(file).inserted {
                    problems.append("“\(file.lastPathComponent)” matches multiple videos. Select the video and subtitle file together.")
                }
                continue
            }
            if let subtitle = japanese {
                do {
                    try await addSubtitle(subtitle, to: movie)
                    if let updated = movies.first(where: { $0.id == movie.id }) { attachedExisting.append(updated) }
                } catch {
                    Diagnostics.failure("library.operation_failed", error)
                    problems.append("\(movie.title): \(error.localizedDescription)")
                    continue // Its translation belongs to the track that was not added.
                }
            }
            if let translation { sidecars.append((movie.id, translation)) }
        }
        var handledSidecars = 0
        for (movieID, sidecar) in sidecars {
            guard let movie = movies.first(where: { $0.id == movieID }) else { continue }
            // Grants are still held here, so a probe failure means the file really is unreadable.
            guard Self.canRead(sidecar) else {
                self.error = "“\(sidecar.lastPathComponent)” could not be read. Select it together with the video, or use Add a folder…; if it lives in Dropbox or iCloud, make sure it is downloaded."
                continue
            }
            guard movie.subtitleFile != nil else {
                self.error = "“\(sidecar.lastPathComponent)” holds translations, but “\(movie.title)” has no Japanese subtitles yet. Open the video together with its Japanese subtitle file and the translation, or use Add a folder…."
                continue
            }
            importStatus = "Importing translations for \(movie.title)…"
            do {
                // Only a video chosen with the file, or its folder, was chosen for a change.
                _ = try await importTranslations(sidecar, for: movie, replacing: handledMovies.contains(movieID))
                handledSidecars += 1
                if !handledMovies.contains(movieID), !attachedExisting.contains(where: { $0.id == movieID }) {
                    attachedExisting.append(movie)
                }
            }
            catch { Diagnostics.failure("library.operation_failed", error); problems.append("\(sidecar.lastPathComponent): \(error.localizedDescription)") }
        }
        if !problems.isEmpty { self.error = problems.joined(separator: "\n\n") }
        if !opened.isEmpty { return opened.count == 1 ? opened.first : nil }
        if !problems.isEmpty { return nil }
        if attachedExisting.count == 1 { return attachedExisting.first }
        if !subtitles.isEmpty && attachedExisting.isEmpty && handledSidecars == 0 && self.error == nil {
            if subtitles.allSatisfy(SubtitleSelection.isTranslationSidecar) {
                self.error = "No matching video found. Select the video, Japanese subtitles and matching .translated.srt together, or import the translation in Subtitle Settings."
            } else if let other = SubtitleSelection.otherLanguage(movieStems: movies.map(\.title), files: subtitles) {
                self.error = "“\(other.lastPathComponent)” is not Japanese. To add a translation with the same lines as the Japanese subtitles, name it like the video and end the name with .translated.srt."
            } else {
                self.error = subtitles.count == 1
                    ? "Could not find a video matching “\(subtitles[0].lastPathComponent)” in Video. Add the video first, or select the video and subtitle file together."
                    : "Could not find matching videos in Video for the selected subtitle files. Add the videos first, or select them together with their subtitles."
            }
        }
        return nil
    }

    /// The sandbox lets `access()` succeed on files the app cannot open, so really open it.
    nonisolated static func canRead(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        try? handle.close(); return true
    }

    /// A received file leaves the Inbox as soon as the caller sees a successful import.
    /// Keep the live library in step with its durable index, including on a full disk.
    private func commitImport(_ change: () -> Void) throws {
        let oldMovies = movies, oldStates = states, oldDirty = dirtyStates, oldRemovals = pendingRemovals
        change()
        do { try writeSnapshot() }
        catch {
            movies = oldMovies; states = oldStates; dirtyStates = oldDirty
            pendingRemovals = oldRemovals
            throw error
        }
    }

    private func importVideo(_ url: URL, storage: VideoStorage) async throws -> LocalMovie {
        guard !writesBlocked else { throw CocoaError(.fileWriteNoPermission) }
        Diagnostics.record("import.video_started", ["external": .flag(storage == .external)])
        if storage == .external {
            let linked = try await Task.detached(priority: .userInitiated) { try MediaImporter.linkVideo(url) }.value
            let previous = movies.first { $0.id == linked.id }
            var movie = previous ?? LocalMovie(id: linked.id, title: url.deletingPathExtension().lastPathComponent,
                                               bookmark: linked.bookmark, addedAt: Date())
            movie.bookmark = linked.bookmark; movie.localVideoFile = nil
            try commitImport {
                if let index = movies.firstIndex(where: { $0.id == movie.id }) { movies[index] = movie }
                else { movies.append(movie) }
                if states[movie.id] == nil {
                    states[movie.id] = MovieState(id: movie.id, title: movie.title); dirtyStates.insert(movie.id)
                }
            }
            // Release only our old copy after the replacement bookmark is durably saved.
            // Never delete the chosen source, even if it happens to be our previous Media file.
            if let file = previous?.localVideoFile {
                let oldCopy = root.appendingPathComponent("Media").appendingPathComponent(file)
                if oldCopy.standardizedFileURL.resolvingSymlinksInPath() != url.standardizedFileURL.resolvingSymlinksInPath() {
                    do { try FileManager.default.removeItem(at: oldCopy) }
                    catch CocoaError.fileNoSuchFile { }
                    catch { Diagnostics.failure("library.operation_failed", error); self.error = "The video is linked, but its old local copy could not be removed: \(error.localizedDescription)" }
                }
            }
            Diagnostics.record("import.video_linked", ["movie": .id(movie.id)])
            onChange?(); return movie
        }
        let root = root, existing = movies
        let imported = try await Task.detached(priority: .userInitiated) {
            try MediaImporter.video(url, root: root, movies: existing)
        }.value
        let id = imported.id
        let local = root.appendingPathComponent("Media").appendingPathComponent(imported.filename)
        guard FileManager.default.fileExists(atPath: local.path) else { throw CocoaError(.fileNoSuchFile) }
        Diagnostics.record("import.video_copied", ["movie": .id(id)])
        let index = movies.firstIndex(where: { $0.id == id })
        var movie = index.map { movies[$0] } ?? LocalMovie(id: id, title: url.deletingPathExtension().lastPathComponent,
                                                         bookmark: Data(), addedAt: Date())
        movie.localVideoFile = imported.filename
        movie.bookmark = Data()
        do {
            try commitImport {
                if let index { movies[index] = movie }
                else {
                    movies.append(movie)
                    if states[id] == nil { states[id] = MovieState(id: id, title: movie.title) }
                    dirtyStates.insert(id)
                }
            }
        } catch {
            // A preexisting copy, or the repair of a missing indexed file, still belongs to the reader.
            if imported.created, !movies.contains(where: { $0.localVideoFile == imported.filename }) {
                try? FileManager.default.removeItem(at: local)
            }
            throw error
        }
        if index == nil { onChange?() }
        return movie
    }

    func resolve(_ movie: LocalMovie) throws -> URL {
        let movie = movies.first(where: { $0.id == movie.id }) ?? movie
        if let file = movie.localVideoFile { return root.appendingPathComponent("Media").appendingPathComponent(file) }
        let resolved = try MediaImporter.resolveBookmark(movie.bookmark)
        if let bookmark = resolved.renewedBookmark, let index = movies.firstIndex(where: { $0.id == movie.id }) {
            movies[index].bookmark = bookmark; persist()
        }
        return resolved.url
    }

    func prepareExternalVideo(_ movie: LocalMovie, unavailable: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) async throws -> ExternalVideoAccess {
        // Bookmark resolution, provider coordination and fingerprint reads can all wait on a drive.
        let prepared = try await Task.detached(priority: .userInitiated) {
            let resolved = try MediaImporter.resolveBookmark(movie.bookmark)
            let access = try ExternalVideoAccess(url: resolved.url, movieID: movie.id, unavailable: unavailable)
            return (access, resolved.renewedBookmark)
        }.value
        guard !Task.isCancelled else { prepared.0.close(); throw CancellationError() }
        if let bookmark = prepared.1, let index = movies.firstIndex(where: { $0.id == movie.id && $0.bookmark == movie.bookmark }) {
            movies[index].bookmark = bookmark; persist()
        }
        return prepared.0
    }

    /// Resolve the current track from the library. A player can still hold the movie value
    /// from before its Japanese subtitles were attached or replaced.
    /// `replacing: false` adds missing lines and refuses a file that would change one.
    @discardableResult
    func importTranslations(_ url: URL, for movie: LocalMovie, replacing: Bool = true) async throws -> Int {
        guard !writesBlocked else { throw CocoaError(.fileWriteNoPermission) }
        guard let name = movies.first(where: { $0.id == movie.id })?.subtitleFile else {
            throw PretranslatedSRT.InvalidFile(reason: "Add Japanese subtitles to the video first.")
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if !replacing, let track = try await loadTrack(for: movie) {
            let saved = try await translatedLines(for: movie, track: track)
            let lines = try await Task.detached(priority: .userInitiated) {
                try PretranslatedSRT.parse(MediaImporter.subtitle(url), source: track)
            }.value
            guard lines.allSatisfy({ saved[$0.cue.id] == nil || saved[$0.cue.id] == $0.translation }) else { throw SubtitlesKept() }
        }
        let count = try await sidecars.merge(url, root: root, movieID: movie.id, japanese: name)
        translationRevision &+= 1
        return count
    }

    func translatedLines(for movie: LocalMovie, track: SubtitleTrack) async throws -> [String: String] {
        let lines = try await sidecars.read(root: root, movieID: movie.id, fingerprint: track.fingerprint)
        guard !translations.isEmpty else { return lines }
        return try await Self.addingImportedEntries(to: lines, records: translations, movieID: movie.id, track: track)
    }

    // Older libraries can have individual imported entries. Keep per-cue hashing
    // off the main actor when history visits many tracks in succession.
    @concurrent private static func addingImportedEntries(to imported: [String: String],
        records: [String: TranslationEntry], movieID: String, track: SubtitleTrack) async throws -> [String: String] {
        var lines = imported
        for cue in track.cues where lines[cue.id] == nil {
            try Task.checkCancellation()
            let key = PretranslatedSRT.key(movieID: movieID, track: track, cue: cue)
            if let entry = records[key] { lines[cue.id] = entry.translation }
        }
        return lines
    }

    func localTranslations(for movie: LocalMovie, track: SubtitleTrack) async throws -> [String: TranslationEntry] {
        try await sidecars.readLocal(root: root, movieID: movie.id, fingerprint: track.fingerprint)
    }

    func saveLocalTranslations(_ batch: [TranslationEntry], for source: LocalMovie,
                               track: SubtitleTrack) async throws -> [TranslationEntry] {
        guard !writesBlocked else { throw VideoLocalTranslation.Failure.notWritable }
        guard let movie = movies.first(where: { $0.id == source.id }),
              movie.addedAt == source.addedAt, movie.subtitleFile == source.subtitleFile else {
            throw VideoLocalTranslation.Failure.changed
        }
        let inserted = try await sidecars.saveLocal(batch, root: root, movieID: movie.id, fingerprint: track.fingerprint)
        if !inserted.isEmpty { translationRevision &+= 1 }
        return inserted
    }

    /// An imported line always takes priority. Only fill missing cues with a
    /// previously saved response for this exact movie and subtitle track.
    func displayTranslations(for movie: LocalMovie, track: SubtitleTrack) async throws -> [String: String] {
        var lines = try await translatedLines(for: movie, track: track)
        let local = try await localTranslations(for: movie, track: track)
        guard !translations.isEmpty || !local.isEmpty else { return lines }
        let cache = try await VideoTranslationCache.load(translations, movieID: movie.id)
        for cue in track.cues where lines[cue.id] == nil {
            lines[cue.id] = cache.responses(movieID: movie.id, track: track, cue: cue, local: local[cue.id]).first?.translation
        }
        return lines
    }

    struct SubtitlesKept: LocalizedError {
        var errorDescription: String? {
            "The video already has other subtitles, so these were not added and nothing was changed. To replace them, play the video and open Subtitle Settings."
        }
    }

    /// Subtitles opened without a video go to the one they are named after. Nobody chose that video, so this
    /// only adds a missing track. The same content needs no change: another copy would hide its translations.
    private func addSubtitle(_ url: URL, to movie: LocalMovie) async throws {
        guard let name = movie.subtitleFile,
              FileManager.default.fileExists(atPath: root.appendingPathComponent("Subtitles").appendingPathComponent(name).path) else {
            return try await attachSubtitle(url, to: movie.id)
        }
        let selected = try await Task.detached(priority: .userInitiated) {
            try SubtitleTrack(data: MediaImporter.subtitle(url), filename: url.lastPathComponent)
        }.value
        // A saved track that cannot be read any more is still not this one.
        guard let current = try? await loadTrack(for: movie), current.cues == selected.cues else { throw SubtitlesKept() }
    }

    func attachSubtitle(_ url: URL, to id: String, ifStillMissingFor original: LocalMovie? = nil) async throws {
        guard !writesBlocked else { throw CocoaError(.fileWriteNoPermission) }
        if SubtitleSelection.isTranslationSidecar(url) {
            guard let movie = movies.first(where: { $0.id == id }) else { throw CocoaError(.fileNoSuchFile) }
            try await importTranslations(url, for: movie)
            return
        }
        Diagnostics.record("import.subtitle_started", ["movie": .id(id)])
        defer { Diagnostics.record("import.subtitle_finished", ["movie": .id(id)]) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let directory = root.appendingPathComponent("Subtitles")
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        let (track, name) = try await Task.detached(priority: .userInitiated) {
            let data = try MediaImporter.subtitle(url)
            let track = try SubtitleTrack(data: data, filename: url.lastPathComponent)
            let name = track.fingerprint + "." + url.pathExtension.lowercased()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: staged)
            return (track, name)
        }.value
        guard let index = movies.firstIndex(where: { $0.id == id }) else { return }
        if let original {
            try Task.checkCancellation()
            // A manual attachment or a remove/reimport while speech analysis was running wins.
            guard movies[index].addedAt == original.addedAt, movies[index].subtitleFile == nil else { return }
        }
        let fm = FileManager.default
        let target = directory.appendingPathComponent(name)
        let created = !fm.fileExists(atPath: target.path)
        if created { try fm.moveItem(at: staged, to: target) }
        else { _ = try fm.replaceItemAt(target, withItemAt: staged) }
        // Re-attaching the same track must not dirty the synced state.
        let changed = movies[index].subtitleFile != name || states[id]?.subtitleHash.value != track.fingerprint
        if changed {
            do {
                try commitImport {
                    movies[index].subtitleFile = name
                    movies[index].subtitleName = url.lastPathComponent
                    movies[index].grammarRevision = nil
                    states[id]?.subtitleHash = stamp(track.fingerprint)
                    dirtyStates.insert(id)
                }
            } catch {
                if created, !movies.contains(where: { $0.subtitleFile == name }) { try? fm.removeItem(at: target) }
                throw error
            }
        }
        // Only a committed manual attachment should stop an active speech job.
        if original == nil { cancelTranscription(id) }
        pendingSubtitleOffers.removeAll { $0.id == id }
        if changed { onChange?() }
    }

    func loadTrack(for movie: LocalMovie) async throws -> SubtitleTrack? {
        guard let name = movies.first(where: { $0.id == movie.id })?.subtitleFile else { return nil }
        let url = root.appendingPathComponent("Subtitles").appendingPathComponent(name)
        return try await Task.detached(priority: .userInitiated) {
            try SubtitleTrack(data: Data(contentsOf: url), filename: name)
        }.value
    }

    func track(for movie: LocalMovie) throws -> SubtitleTrack? {
        guard let current = movies.first(where: { $0.id == movie.id }), let name = current.subtitleFile else { return nil }
        return try SubtitleTrack(data: Data(contentsOf: root.appendingPathComponent("Subtitles").appendingPathComponent(name)), filename: name)
    }

    /// Idempotent on restart, including after a reimport or a shared subtitle.
    private func finishRemoval(_ removal: Removal) throws {
        let name = removal.name
        // Old recovery versions indexed arbitrary filenames. Forget those
        // records when requested without treating the file as app-owned.
        guard let stem = removal.ownedID else {
            pendingRemovals.remove(removal)
            return
        }
        let inUse = movies.contains { movie in
            switch removal.folder {
            case .media:
                // A bookmark may itself point to an earlier content-addressed copy.
                return movie.localVideoFile == name || (movie.isExternal && movie.id == stem)
            case .subtitles: return movie.subtitleFile == name
            }
        }
        if !inUse {
            let directory = root.appendingPathComponent(removal.folder.rawValue)
            let file = directory.appendingPathComponent(name)
            do {
                guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
                      try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
                      try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try FileManager.default.removeItem(at: file)
            } catch CocoaError.fileReadNoSuchFile { /* Already removed. */ }
            catch CocoaError.fileNoSuchFile { /* Already removed. */ }
        }
        pendingRemovals.remove(removal)
    }

    func remove(_ requested: LocalMovie) {
        guard !writesBlocked else {
            if error == nil { error = "This video library is read-only. Restart Seiun before removing a video." }
            return
        }
        guard let index = movies.firstIndex(where: { $0.id == requested.id && $0.addedAt == requested.addedAt }) else { return }
        let movie = movies[index]
        // An import can change a link into an owned copy while the removal
        // dialog is open, retaining both the content ID and the original date.
        guard movie.localVideoFile == requested.localVideoFile, movie.bookmark == requested.bookmark else {
            if error == nil { error = "This video’s location changed. Review it in the library before removing it." }
            return
        }
        let video = movie.localVideoFile.map { Removal(folder: .media, name: $0) }
        let subtitle = movie.subtitleFile.map { Removal(folder: .subtitles, name: $0) }
        // Commit the row removal and cleanup intent together. A failed write
        // leaves both the row and its files intact.
        do {
            try commitImport {
                movies.remove(at: index)
                if let video { pendingRemovals.insert(video) }
                if let subtitle { pendingRemovals.insert(subtitle) }
            }
        } catch {
            Diagnostics.failure("library.save_failed", error)
            self.error = "Could not save your library: \(error.localizedDescription)"
            return
        }
        if let video {
            do { try finishRemoval(video) }
            catch {
                Diagnostics.failure("library.operation_failed", error)
                self.error = "Could not remove the imported video: \(error.localizedDescription)"
                // Leave the row available for another attempt when the file is busy.
                do {
                    try commitImport {
                        movies.insert(movie, at: index)
                        pendingRemovals.remove(video)
                        if let subtitle { pendingRemovals.remove(subtitle) }
                    }
                } catch { Diagnostics.failure("library.save_failed", error) }
                return
            }
        }
        pendingSubtitleOffers.removeAll { $0.id == movie.id }
        cancelTranscription(movie.id)
        // Synced state and translations stay so the video reconnects later.
        if let subtitle {
            do { try finishRemoval(subtitle) }
            catch {
                Diagnostics.failure("library.operation_failed", error)
                self.error = "Could not remove the subtitle copy. Seiun will retry on restart."
            }
        }
        if video != nil || subtitle != nil { persist() }
    }

    func markAllForSync() throws {
        dirtyStates.formUnion(states.keys); dirtyTranslations.formUnion(translations.keys); try persistForSync()
    }

    private func pendingTranslationMarkers() throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: pendingTranslationsDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "pending" }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
    }

    /// The commit boundary for replacing a media reference. Journal cleanup is separate: an
    /// error after an atomic index write must not roll back only the in-memory movie location.
    private func writeSnapshot() throws {
        // Keep the launch-time explanation on screen instead of a generic permission error.
        guard !writesBlocked else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshot = Snapshot(movies: movies, states: states, dirtyStates: dirtyStates,
                                dirtyTranslations: dirtyTranslations, progress: progressJournal,
                                pendingRemovals: pendingRemovals.isEmpty ? nil : pendingRemovals)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(snapshot).write(to: root.appendingPathComponent("library.json"), options: .atomic)
        if Self.loaded === self {
            UserDefaults.standard.set(progressJournal.pending.values.contains { !$0.isEmpty }, forKey: Self.pendingPositionsKey)
        }
    }

    /// Cloud checkpoints may advance only after this succeeds, including previously unsaved edits.
    func persistForSync() throws {
        do {
            try writeSnapshot()
            // loadLibrary() can save a repaired index before translations are read. Keep the
            // journal until all saved translations and their pending flags are in this snapshot.
            if translationsLoaded {
                for marker in try pendingTranslationMarkers() {
                    let id = marker.deletingPathExtension().lastPathComponent
                    let file = root.appendingPathComponent("Translations").appendingPathComponent(id + ".json")
                    // Keep intent for an existing file that could not be decoded/read this launch.
                    var missing = false
                    if translations[id] == nil {
                        do { _ = try FileManager.default.attributesOfItem(atPath: file.path) }
                        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { missing = true }
                        // Permission and I/O errors propagate; they do not prove the JSON is gone.
                    }
                    if translations[id] != nil || missing {
                        try FileManager.default.removeItem(at: marker)
                    }
                }
            }
        } catch {
            self.error = "Could not save your library: \(error.localizedDescription)"
            throw error
        }
    }

    private func persist() {
        do { try persistForSync() }
        catch { Diagnostics.failure("library.save_failed", error) }
    }
}

extension VideoLibraryStore {
    /// Use the most recent local or remote checkpoint for each episode. A download
    /// alone is never evidence that earlier episodes have been watched. Specials (season 0)
    /// follow the seasons, although the list shows them first.
    func suggestedEpisode(in items: [BookSyncVideo], installed: Set<String>,
                          watched: [String: VideoProgress], failed: Set<String> = []) -> BookSyncVideo? {
        guard items.first?.episodeInfo.showKey != nil else { return nil }
        let account = progressSync.config?.account
        let numbered = items.filter { $0.episodeInfo.episode != nil }
        let ordered = numbered.isEmpty ? items : numbered
        guard !ordered.contains(where: { failed.contains($0.id) }) else { return nil }
        /// Whether an episode that was started was also watched to its end; nil for one never started.
        func finished(_ item: BookSyncVideo) -> Bool? {
            let remote = watched[item.id]
            let local = states[item.id].flatMap { VideoProgress.saved(scoped($0, account: account)) }
            guard let point = [remote, local].compactMap({ $0 }).max(), point.positionMs > 0 else { return nil }
            let duration = point.durationMs > 0 ? point.durationMs : max(remote?.durationMs ?? 0, local?.durationMs ?? 0)
            return duration > 0 && (duration - point.positionMs <= 1_000
                || Double(point.positionMs) >= 0.95 * Double(duration))
        }
        func missing(_ item: BookSyncVideo) -> Bool { !installed.contains(item.id) }
        func nextMissing(_ episodes: [BookSyncVideo]) -> BookSyncVideo? {
            let watchedTo = episodes.lastIndex { finished($0) != nil }.map { $0 + 1 } ?? 0
            return episodes[watchedTo...].first(where: missing)
        }
        if let current = ordered.last(where: { finished($0) != nil }), finished(current) == false, missing(current) {
            return current
        }
        return nextMissing(ordered.filter { $0.episodeInfo.season != 0 })
            ?? nextMissing(ordered.filter { $0.episodeInfo.season == 0 })
    }

    func assignEpisode(_ entry: BookSyncVideo, to movie: LocalMovie) throws {
        guard entry.id == movie.id, movies.contains(where: { $0.id == movie.id && $0.addedAt == movie.addedAt })
        else { throw VideoTransferError.changed }
        try applyEpisodes([entry])
    }

    /// Another device may assign an already downloaded file to a show.
    /// Update the snapshot once without touching the media, tracks or playback clock.
    func applyEpisodes(_ entries: [BookSyncVideo]) throws {
        var byID = [String: BookSyncVideo]()
        for entry in entries where entry.isValid { byID[entry.id] = entry }
        var updated = movies
        var changed = false
        for (index, movie) in movies.enumerated() {
            guard var item = byID[movie.id] else { continue }
            if item.show == nil {
                // An old entry has only its title. Keep what its neighbours in the catalogue say about it,
                // because this device may never hold them.
                let info = item.episodeInfo
                guard movie.show == nil, info.showKey != nil else { continue }
                (item.show, item.season, item.episode) = (info.show, info.season, info.episode)
            }
            guard movie.show != item.show || movie.season != item.season || movie.episode != item.episode else { continue }
            updated[index].show = item.show
            updated[index].season = item.season
            updated[index].episode = item.episode
            changed = true
        }
        guard changed else { return }
        let previous = movies
        movies = updated
        do { try writeSnapshot() }
        catch { movies = previous; throw error }
    }

    func transferSource(for movie: LocalMovie) async throws -> VideoTransferSource {
        guard let track = try await loadTrack(for: movie) else { throw VideoTransferError.missingText }
        let lines = try await translatedLines(for: movie, track: track)
        guard !lines.isEmpty else { throw VideoTransferError.missingText }
        guard let current = movies.first(where: { $0.id == movie.id }),
              current.addedAt == movie.addedAt, current.subtitleFile == movie.subtitleFile else {
            throw VideoTransferError.changed
        }
        return VideoTransferSource(movie: current, root: root, track: track, lines: lines)
    }

    /// A device restore can bring back library.json and the subtitle tracks without
    /// Media/, whose large copies are excluded from device backups. Never treat a
    /// linked drive or a temporarily unreadable file as a missing local copy.
    nonisolated private static func missingCopy(_ movie: LocalMovie, root: URL) -> Bool {
        guard let name = movie.localVideoFile else { return false }
        let file = root.appendingPathComponent("Media").appendingPathComponent(name)
        do { _ = try FileManager.default.attributesOfItem(atPath: file.path) }
        catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { return true }
        catch { return false }
        return false
    }

    @concurrent static func missingCopies(in movies: [LocalMovie], root: URL) async -> Set<String> {
        Set(movies.filter { missingCopy($0, root: root) }.map(\.id))
    }

    func grammarSubject(movieID: String, fingerprint: String) -> VideoGrammarCache.Subject {
        let revision = movies.first { $0.id == movieID }?.grammarRevision
        return .video(movieID: movieID, fingerprint: fingerprint, revision: revision)
    }

    /// All network work and file validation finish in private staging. Only publish the
    /// movie once both subtitle files are ready. Never replace a local or linked copy.
    func install(_ download: DownloadedVideo, duration: Double? = nil, account: String? = nil,
                 isCurrent: () -> Bool) async throws {
        let entry = download.entry
        let fm = FileManager.default
        let videoName = entry.id + "." + entry.container
        let subName = download.track.fingerprint + ".srt"
        let subs = root.appendingPathComponent("Subtitles", isDirectory: true)
        var media = root.appendingPathComponent("Media", isDirectory: true)
        let video = media.appendingPathComponent(videoName)
        let prior = movies.first { $0.id == entry.id }
        func check() throws {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            guard !writesBlocked else { throw CocoaError(.fileWriteNoPermission) }
            let current = movies.first { $0.id == entry.id }
            guard !fm.fileExists(atPath: video.path), current?.addedAt == prior?.addedAt,
                  current?.subtitleFile == prior?.subtitleFile,
                  current?.localVideoFile == prior?.localVideoFile else {
                throw VideoTransferError.existing
            }
            if let current, !Self.missingCopy(current, root: root) { throw VideoTransferError.existing }
        }
        try check()
        // An existing track may include newer local notes. Restore just the video
        // when that track is still here, otherwise install the full bundle.
        let keepTrack = prior?.subtitleFile.map { fm.fileExists(atPath: subs.appendingPathComponent($0).path) } ?? false
        let translations = keepTrack ? nil : try await sidecars.stage(download, root: root)
        defer { if let staged = translations?.staged { try? fm.removeItem(at: staged) } }
        // This is the last suspension point. Publish all three files and the index in
        // one main-actor turn, keeping any earlier local translation until commit.
        try check()
        try fm.createDirectory(at: subs, withIntermediateDirectories: true)
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try media.setResourceValues(values)
        let sub = subs.appendingPathComponent(subName)
        let needsSource = !keepTrack && !fm.fileExists(atPath: sub.path)
        var committed = false
        if needsSource { try fm.moveItem(at: download.source, to: sub) }
        defer { if !committed && needsSource { try? fm.moveItem(at: sub, to: download.source) } }
        try fm.moveItem(at: download.video, to: video)
        defer { if !committed { try? fm.moveItem(at: video, to: download.video) } }
        var movie = prior ?? LocalMovie(id: entry.id, title: entry.title, bookmark: Data(), addedAt: Date())
        movie.localVideoFile = videoName
        if entry.show != nil {
            movie.show = entry.show
            movie.season = entry.season
            movie.episode = entry.episode
        }
        let previous = states[entry.id]
        if !keepTrack {
            movie.subtitleFile = subName
            movie.subtitleName = entry.title + ".ja.srt"
            movie.grammarRevision = account.map {
                .init(account: $0, entry: entry, verifiedFingerprint: download.track.fingerprint)
            }
            var state = previous ?? MovieState(id: entry.id, title: movie.title)
            if let duration, previous == nil { state.duration = stampAutomatic(duration) }
            state.subtitleHash = stamp(download.track.fingerprint)
            states[entry.id] = state
        }
        let previousMovies = movies
        if let index = movies.firstIndex(where: { $0.id == entry.id }) { movies[index] = movie }
        else { movies.append(movie) }
        do {
            if let translations { try translations.publish { try writeSnapshot() } }
            else { try writeSnapshot() }
            committed = true
        }
        catch {
            states[entry.id] = previous
            movies = previousMovies
            throw error
        }
        translationRevision &+= 1
        onChange?()
    }
}
