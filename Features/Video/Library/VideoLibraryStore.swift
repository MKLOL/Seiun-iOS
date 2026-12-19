//
//  VideoLibraryStore.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import Observation
import ViewerCore

nonisolated struct LocalMovie: Codable, Identifiable, Sendable {
    let id: String
    var title: String
    var bookmark: Data
    var localVideoFile: String?
    var subtitleFile: String?
    var subtitleName: String?
    var addedAt: Date
    var isExternal: Bool { localVideoFile == nil && !bookmark.isEmpty }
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

@MainActor @Observable
final class VideoLibraryStore {
    static let shared = VideoLibraryStore()
    struct PlaybackRequest: Identifiable {
        let id = UUID()
        let movie: LocalMovie
    }
    /// Transient handoff from file opens to the single library/player window.
    var requestedPlayback: PlaybackRequest?
    private(set) var movies: [LocalMovie] = []
    private(set) var states: [String: MovieState] = [:]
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
    /// Imports a `<video>.translated.srt` sidecar for a movie whose Japanese track is attached;
    /// wired by the app to the translation controller. Returns the number of lines imported.
    var importTranslations: ((URL, LocalMovie) async throws -> Int)?
    let root: URL
    let writer: String
    /// Set when the saved library could not be read and could not be backed up: nothing may
    /// overwrite it until the user restarts with the problem resolved.
    private(set) var writesBlocked = false
    private var translationsLoaded = false
    private var pendingTranslationsDirectory: URL { root.appendingPathComponent("PendingTranslations") }

    private struct Snapshot: Codable {
        static let currentVersion = 1
        var version: Int? = Snapshot.currentVersion
        var movies: [LocalMovie]
        var states: [String: MovieState]
        var dirtyStates: Set<String>
        var dirtyTranslations: Set<String>
    }
    /// Recovers whatever still decodes from a library written by another build or damaged on disk.
    private struct LenientSnapshot: Decodable {
        var movies: [Lossy<LocalMovie>]?
        var states: [String: Lossy<MovieState>]?
        var dirtyStates: Set<String>?
        var dirtyTranslations: Set<String>?
    }

    init(directory: URL? = nil, defaults: UserDefaults = .standard) {
        Diagnostics.record("library.load_started")
        defer { Diagnostics.record("library.load_finished", ["movies": .count(movies.count), "translations": .count(translations.count), "writes_blocked": .flag(writesBlocked)]) }
        root = directory ?? (try? VideoFiles.directory()) ?? FileManager.default.temporaryDirectory.appendingPathComponent("HoshiVideo")
        writer = defaults.string(forKey: VideoDefaults.writerKey) ?? UUID().uuidString
        defaults.set(writer, forKey: VideoDefaults.writerKey)
        loadLibrary()
        sweepAbandonedImports()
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
        if previousDirty != dirtyTranslations || !pending.isEmpty { persist() }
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

    /// Imported copies are named by content hash, so a lost index can be rebuilt from `Media/`
    /// and re-linked to synced state and already-attached subtitles.
    private func rescueOrphanedMedia() {
        let media = root.appendingPathComponent("Media"), subtitles = root.appendingPathComponent("Subtitles")
        var known = Set(movies.map(\.id))
        let files = ((try? FileManager.default.contentsOfDirectory(at: media, includingPropertiesForKeys: nil)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
        for file in files where file.pathExtension != "importing" && !file.pathExtension.isEmpty {
            let id = file.deletingPathExtension().lastPathComponent
            // A movie re-imported with another container keeps one entry per content hash.
            guard !known.contains(id) else { continue }
            known.insert(id)
            let title = states[id]?.title ?? "Recovered video \(id.prefix(8))"
            movies.append(LocalMovie(id: id, title: title, bookmark: Data(), localVideoFile: file.lastPathComponent, addedAt: Date()))
        }
        restoreMissingMovieStates()
        let attached = ((try? FileManager.default.contentsOfDirectory(at: subtitles, includingPropertiesForKeys: nil)) ?? []).map(\.lastPathComponent)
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
        for file in (try? FileManager.default.contentsOfDirectory(at: media, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "importing" {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func state(for movie: LocalMovie) -> MovieState { states[movie.id] ?? MovieState(id: movie.id, title: movie.title) }

    /// `notifySync: false` saves the change for the next sync without asking for one; periodic
    /// playback progress uses it so a study session does not wake the radio by itself.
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

    private var queuedImports: [(urls: [URL], openForPlayback: Bool, storage: VideoStorage, completion: CheckedContinuation<LocalMovie?, Never>)] = []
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
    @discardableResult func importURLs(_ urls: [URL], openForPlayback: Bool = false, storage: VideoStorage = .copy) async -> LocalMovie? {
        Diagnostics.record("import.queued", ["files": .count(urls.count), "autoplay": .flag(openForPlayback), "external": .flag(storage == .external), "queue_depth": .count(queuedImports.count)])
        // Each caller waits for its own result, including a file-picker open queued behind Finder.
        return await withCheckedContinuation { completion in
            queuedImports.append((urls, openForPlayback, storage, completion))
            guard !drainingImports else { return }
            drainingImports = true
            Task {
                while !queuedImports.isEmpty {
                    let request = queuedImports.removeFirst()
                    activeImportURLs = request.urls
                    let movie = await performImportURLs(request.urls, storage: request.storage)
                    activeImportURLs = []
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

    private func performImportURLs(_ urls: [URL], storage: VideoStorage) async -> LocalMovie? {
        let started = ProcessInfo.processInfo.systemUptime
        Diagnostics.record("import.started", ["count": .count(urls.count), "external": .flag(storage == .external)])
        importStatus = "Opening files…"
        defer {
            importStatus = nil
            Diagnostics.record("import.finished", ["elapsed": .number(ProcessInfo.processInfo.systemUptime - started), "error_present": .flag(error != nil), "movies": .count(movies.count)])
        }
        let subtitleExtensions = SubtitleSelection.extensions
        let folderVideoExtensions: Set<String> = ["mkv", "mp4", "m4v", "avi", "mov", "webm", "ts", "m2ts", "wmv", "flv", "ogv"]
        let isFolderVideo: (URL) -> Bool = { folderVideoExtensions.contains($0.pathExtension.lowercased()) || VideoOpenedFile.isVideo($0) }
        let subtitles = urls.filter { subtitleExtensions.contains($0.pathExtension.lowercased()) }
        var handledMovies: Set<String> = []
        // Every URL the user chose is security-scoped: hold all of their grants for the whole
        // import (folder grants must outlive the loop so sidecars found inside still open), and
        // only probe readability while they are active.
        let granted = urls.filter { $0.startAccessingSecurityScopedResource() }
        Diagnostics.record("import.grants_acquired", ["selected": .count(urls.count), "granted": .count(granted.count)])
        defer { granted.forEach { $0.stopAccessingSecurityScopedResource() } }
        // Translation sidecars opened with a video, folder, or on their own are imported once the
        // movie has its Japanese track; `SubtitleSelection` never treats them as that track.
        // A sidecar the user selected always wins over one merely found next to the video.
        var sidecars: [(movieID: String, url: URL)] = []
        var opened: [LocalMovie] = []
        for url in urls where !subtitleExtensions.contains(url.pathExtension.lowercased()) {
            do {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey])
                if values.isDirectory == true {
                    let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                    let videos = children.filter(isFolderVideo)
                    let files = SubtitleSelection.candidates(selected: subtitles, listed: children)
                    let selected = SubtitleSelection.assignments(movieStems: movies.map(\.title) + videos.map { $0.deletingPathExtension().lastPathComponent }, files: files)
                    for video in videos {
                        do {
                            importStatus = "\(storage == .external ? "Linking" : "Importing") \(video.lastPathComponent)…"
                            let movie = try await importVideo(video, storage: storage)
                            handledMovies.insert(movie.id); opened.append(movie)
                            let stem = video.deletingPathExtension().lastPathComponent
                            if let sub = selected[stem] {
                                try await attachSubtitle(sub, to: movie.id)
                            }
                            if let sidecar = SubtitleSelection.translationSidecar(for: stem, files: subtitles) ?? SubtitleSelection.translationSidecar(for: stem, files: files) { sidecars.append((movie.id, sidecar)) }
                        } catch { Diagnostics.failure("library.operation_failed", error); self.error = "\(video.lastPathComponent): \(error.localizedDescription)" }
                    }
                } else {
                    importStatus = "Opening \(url.lastPathComponent)…"
                    let movie = try await importVideo(url, storage: storage)
                    handledMovies.insert(movie.id); opened.append(movie)
                    // Files next to the video are only readable when the user selected them or opened
                    // their folder (the sandbox grants nothing for a listed sibling), so use the ones
                    // that can be read and explain the rest instead of failing the whole open.
                    let listed = (try? FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
                    // Probe only subtitle files: opening a neighbouring cloud-only video would download it.
                    let files = SubtitleSelection.candidates(selected: subtitles, listed: listed.filter { subtitleExtensions.contains($0.pathExtension.lowercased()) && Self.canRead($0) })
                    let stems = movies.map(\.title) + (urls + listed).filter(isFolderVideo).map { $0.deletingPathExtension().lastPathComponent }
                    let stem = url.deletingPathExtension().lastPathComponent
                    if let sub = SubtitleSelection.assignments(movieStems: stems, files: files)[stem] {
                        try await attachSubtitle(sub, to: movie.id)
                    } else if movies.first(where: { $0.id == movie.id })?.subtitleFile == nil,
                              let unreadable = SubtitleSelection.assignments(movieStems: stems, files: listed)[stem] {
                        self.error = "“\(unreadable.lastPathComponent)” is next to the video but could not be read. Select the video and its subtitle files together, or use Open folder…; if it lives in Dropbox or iCloud, make sure it is downloaded."
                    }
                    if let sidecar = SubtitleSelection.translationSidecar(for: stem, files: subtitles) ?? SubtitleSelection.translationSidecar(for: stem, files: files) { sidecars.append((movie.id, sidecar)) }
                }
            } catch { Diagnostics.failure("library.operation_failed", error); self.error = "\(url.lastPathComponent): \(error.localizedDescription)" }
        }
        let assignments = SubtitleSelection.assignments(movieStems: movies.map(\.title), files: subtitles)
        var attachedExisting: [LocalMovie] = []
        for movie in movies where !handledMovies.contains(movie.id) {
            if let subtitle = assignments[movie.title] {
                do {
                    try await attachSubtitle(subtitle, to: movie.id)
                    if let updated = movies.first(where: { $0.id == movie.id }) { attachedExisting.append(updated) }
                } catch { Diagnostics.failure("library.operation_failed", error); self.error = error.localizedDescription }
            }
            if let sidecar = SubtitleSelection.translationSidecar(for: movie.title, files: subtitles) { sidecars.append((movie.id, sidecar)) }
        }
        var handledSidecars = 0
        for (movieID, sidecar) in sidecars {
            guard let movie = movies.first(where: { $0.id == movieID }), let importTranslations else { continue }
            // Grants are still held here, so a probe failure means the file really is unreadable.
            guard Self.canRead(sidecar) else {
                self.error = "“\(sidecar.lastPathComponent)” could not be read. Select it together with the video, or use Open folder…; if it lives in Dropbox or iCloud, make sure it is downloaded."
                continue
            }
            guard movie.subtitleFile != nil else {
                self.error = "“\(sidecar.lastPathComponent)” holds translations, but “\(movie.title)” has no Japanese subtitles yet. Open the video together with its Japanese subtitle file and the translation, or use Open folder…."
                continue
            }
            importStatus = "Importing translations for \(movie.title)…"
            do { _ = try await importTranslations(sidecar, movie); handledSidecars += 1 }
            catch { Diagnostics.failure("library.operation_failed", error); self.error = "\(sidecar.lastPathComponent): \(error.localizedDescription)" }
        }
        if !opened.isEmpty { return opened.count == 1 ? opened.first : nil }
        if attachedExisting.count == 1 { return attachedExisting.first }
        if !subtitles.isEmpty && attachedExisting.isEmpty && handledSidecars == 0 && self.error == nil {
            if subtitles.allSatisfy(SubtitleSelection.isTranslationSidecar) {
                self.error = "Translation subtitle sidecars are not supported yet. Choose a Japanese SRT, ASS, SSA, or WebVTT subtitle file."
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

    private func importVideo(_ url: URL, storage: VideoStorage) async throws -> LocalMovie {
        Diagnostics.record("import.video_started", ["external": .flag(storage == .external)])
        if storage == .external {
            let linked = try await Task.detached(priority: .userInitiated) { try MediaImporter.linkVideo(url) }.value
            let oldMovies = movies, oldStates = states, oldDirty = dirtyStates
            let previous = movies.first { $0.id == linked.id }
            var movie = previous ?? LocalMovie(id: linked.id, title: url.deletingPathExtension().lastPathComponent,
                                               bookmark: linked.bookmark, addedAt: Date())
            movie.bookmark = linked.bookmark; movie.localVideoFile = nil
            if let index = movies.firstIndex(where: { $0.id == movie.id }) { movies[index] = movie }
            else { movies.append(movie) }
            if states[movie.id] == nil {
                states[movie.id] = MovieState(id: movie.id, title: movie.title); dirtyStates.insert(movie.id)
            }
            do { try writeSnapshot() }
            catch { movies = oldMovies; states = oldStates; dirtyStates = oldDirty; throw error }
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
        let root = root
        let imported = try await Task.detached(priority: .userInitiated) { try MediaImporter.video(url, root: root) }.value
        let id = imported.id
        Diagnostics.record("import.video_copied", ["movie": .id(id)])
        if let index = movies.firstIndex(where: { $0.id == id }) {
            movies[index].localVideoFile = imported.filename
            movies[index].bookmark = Data()
            persist(); return movies[index]
        }
        let movie = LocalMovie(id: id, title: url.deletingPathExtension().lastPathComponent, bookmark: Data(), localVideoFile: imported.filename, addedAt: Date())
        movies.append(movie)
        if states[id] == nil { states[id] = MovieState(id: id, title: movie.title) }
        dirtyStates.insert(id); persist(); onChange?()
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

    func attachSubtitle(_ url: URL, to id: String) async throws {
        Diagnostics.record("import.subtitle_started", ["movie": .id(id)])
        defer { Diagnostics.record("import.subtitle_finished", ["movie": .id(id)]) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try await Task.detached(priority: .userInitiated) { try MediaImporter.subtitle(url) }.value
        let track = try SubtitleTrack(data: data, filename: url.lastPathComponent)
        let name = track.fingerprint + "." + url.pathExtension.lowercased()
        let directory = root.appendingPathComponent("Subtitles")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent(name), options: .atomic)
        guard let index = movies.firstIndex(where: { $0.id == id }) else { return }
        // Re-attaching the same track must not dirty the synced state.
        guard movies[index].subtitleFile != name || states[id]?.subtitleHash.value != track.fingerprint else { return }
        movies[index].subtitleFile = name; movies[index].subtitleName = url.lastPathComponent
        update(id) { $0.subtitleHash = stamp(track.fingerprint) }
    }

    func track(for movie: LocalMovie) throws -> SubtitleTrack? {
        guard let current = movies.first(where: { $0.id == movie.id }), let name = current.subtitleFile else { return nil }
        return try SubtitleTrack(data: Data(contentsOf: root.appendingPathComponent("Subtitles").appendingPathComponent(name)), filename: name)
    }

    func remove(_ movie: LocalMovie) {
        if let file = movie.localVideoFile {
            do { try FileManager.default.removeItem(at: root.appendingPathComponent("Media").appendingPathComponent(file)) }
            catch CocoaError.fileNoSuchFile { /* Already absent after a restore or external cleanup. */ }
            catch { Diagnostics.failure("library.operation_failed", error); self.error = "Could not remove the imported video: \(error.localizedDescription)"; return }
        }
        movies.removeAll { $0.id == movie.id }; persist()
        // Synced state and translations stay so the video reconnects later; the subtitle copy does not.
        if let subtitle = movie.subtitleFile, !movies.contains(where: { $0.subtitleFile == subtitle }) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("Subtitles").appendingPathComponent(subtitle))
        }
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
        let snapshot = Snapshot(movies: movies, states: states, dirtyStates: dirtyStates, dirtyTranslations: dirtyTranslations)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(snapshot).write(to: root.appendingPathComponent("library.json"), options: .atomic)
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
