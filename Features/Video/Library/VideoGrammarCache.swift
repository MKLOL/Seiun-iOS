// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import ViewerCore

/// Optional companions to video and manga transfers. No network request here is a prerequisite
/// for installing, reading or playing. The disk layout belongs to this device only.
actor VideoGrammarCache {
    static let shared = VideoGrammarCache(root: (try? VideoFiles.directory())
        ?? FileManager.default.temporaryDirectory.appendingPathComponent("HoshiVideo"))

    /// The same movie and Japanese subtitles can have multiple published translations.
    /// Persist these hashes in the movie index even when the optional download fails.
    nonisolated struct Revision: Codable, Sendable, Equatable {
        let account: String
        let japanese: String
        let translated: String

        init(account: String, entry: BookSyncVideo) {
            self.account = account
            japanese = entry.japanese
            translated = entry.translated
        }
    }

    nonisolated enum Subject: Sendable, Equatable {
        case video(movieID: String, fingerprint: String, revision: Revision? = nil)
        case manga(syncID: String)
    }

    private typealias Library = VideoGrammarNotes.Library
    private typealias Episode = VideoGrammarNotes.Episode

    /// Only publish after both payloads are verified. A failed update or an interrupted download
    /// leaves the old record (and the corresponding immutable library) usable offline.
    private struct Record: Codable {
        let japanese: String
        let translated: String
        let data: Data
    }

    private let root: URL
    private let current: @MainActor @Sendable (HttpSyncConfig) -> Bool
    private var lastEpisode: (url: URL, notes: VideoGrammarNotes?)?
    private var lastLibrary: (url: URL, library: Library)?
    private var libraryLoads: [URL: Task<Library, Error>] = [:]
    private var episodeLoads: [URL: Task<VideoGrammarNotes?, Never>] = [:]
    private var nextCheck: [URL: Date] = [:]
    private var queued: [(HttpSyncConfig, Subject)] = []

    init(root: URL, current: @escaping @MainActor @Sendable (HttpSyncConfig) -> Bool = {
        HttpSyncSettingsStore.shared.currentConfig() == $0
    }) {
        self.root = root
        self.current = current
    }

    private func file(_ config: HttpSyncConfig, _ subject: Subject) -> URL? {
        guard config.isConfigured else { return nil }
        let folder = root.appending(path: "GrammarLessons").appending(path: config.account)
        switch subject {
        case .manga(let syncID):
            guard StatisticsHistory.validID(syncID) else { return nil }
            return folder.appending(path: "manga-" + ContentHash.text(syncID) + ".json")
        case let .video(movieID, fingerprint, revision):
            guard PodcastRules.validID(movieID), PodcastRules.validID(fingerprint) else { return nil }
            var identity = movieID + "|" + fingerprint
            if let revision {
                guard revision.account == config.account, PodcastRules.validID(revision.japanese),
                      PodcastRules.validID(revision.translated) else { return nil }
                identity += "|" + revision.japanese + "|" + revision.translated
            }
            // Unpinned movies keep the original cache path so upgrades work offline.
            return folder.appending(path: ContentHash.text(identity) + ".plist")
        }
    }

    private func read(_ url: URL, limit: Int) throws -> Data {
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard info.isRegularFile == true, let size = info.fileSize, size <= limit else { throw VideoGrammarNotes.Failure.invalid }
        return try Data(contentsOf: url)
    }

    private func write(_ data: Data, to url: URL) throws {
        var folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func libraryFile(_ digest: String, beside file: URL) -> URL {
        file.deletingLastPathComponent().appending(path: digest + ".json")
    }

    private func cachedLibrary(_ digest: String, beside file: URL) throws -> Library {
        let url = libraryFile(digest, beside: file)
        if let lastLibrary, lastLibrary.url == url { return lastLibrary.library }
        let library = try Library(read(url, limit: Library.limit), digest: digest)
        lastLibrary = (url, library)
        return library
    }

    private func readRecord(_ file: URL) throws -> Record {
        try PropertyListDecoder().decode(Record.self, from: read(file, limit: Episode.limit + 1024))
    }

    func cached(_ config: HttpSyncConfig, for subject: Subject) -> VideoGrammarNotes? {
        guard let url = file(config, subject) else { return nil }
        if let lastEpisode, lastEpisode.url == url { return lastEpisode.notes }
        do {
            let episode: Episode
            switch subject {
            case .manga(let syncID):
                episode = try Episode(read(url, limit: Episode.limit), syncID: syncID)
            case .video(_, _, let revision):
                let record = try readRecord(url)
                if let revision, revision.japanese != record.japanese || revision.translated != record.translated {
                    throw VideoGrammarNotes.Failure.invalid
                }
                episode = try Episode(record.data, japanese: record.japanese, translated: record.translated)
            }
            let notes = try VideoGrammarNotes(episode, library: cachedLibrary(episode.library, beside: url))
            lastEpisode = (url, notes)
            return notes
        } catch {
            lastEpisode = (url, nil)
            return nil
        }
    }

    private func library(_ digest: String, beside file: URL, config: HttpSyncConfig,
                         client: any HttpSyncKvTransport) async throws -> Library {
        if let hit = try? cachedLibrary(digest, beside: file) { return hit }
        let url = libraryFile(digest, beside: file)
        if let pending = libraryLoads[url] { return try await pending.value }
        let task = Task {
            guard let fetched = try await client.getBounded(key: Library.key(digest), maxBytes: Library.limit)
            else { throw VideoGrammarNotes.Failure.invalid }
            let library = try Library(fetched.body, digest: digest)
            guard await current(config) else { throw CancellationError() }
            try write(fetched.body, to: url)
            lastLibrary = (url, library)
            return library
        }
        libraryLoads[url] = task
        defer { libraryLoads[url] = nil }
        return try await task.value
    }

    /// Legacy installs kept translations by cue, not the original SRT. A validated local
    /// record is the best evidence of its revision. Otherwise establish membership in the
    /// authenticated catalogue before requesting any movie-specific key. Never infer the
    /// origin from a display name or send an unrelated local movie ID to the service.
    private func legacyRevision(movieID: String, file: URL, config: HttpSyncConfig,
                                client: any HttpSyncKvTransport) async throws -> (String, String)? {
        if let record = try? readRecord(file),
           (try? Episode(record.data, japanese: record.japanese, translated: record.translated)) != nil {
            return (record.japanese, record.translated)
        }
        let key = BookSyncVideo.index + movieID + "/entry.json"
        var listed = false
        try await client.listAll(prefix: BookSyncVideo.index, since: nil) { meta in
            if meta.key == key, (meta.size ?? 0) <= BookSyncVideo.indexLimit { listed = true }
        }
        guard listed, await current(config),
              let fetched = try await client.getBounded(key: key, maxBytes: BookSyncVideo.indexLimit) else { return nil }
        let entry = try JSONDecoder().decode(BookSyncVideo.self, from: fetched.body)
        guard entry.isValid, entry.id == movieID else { return nil }
        return (entry.japanese, entry.translated)
    }

    private func fetch(_ subject: Subject, config: HttpSyncConfig, file: URL,
                       client: any HttpSyncKvTransport) async throws -> VideoGrammarNotes? {
        let episode: Episode
        let data: Data
        switch subject {
        case .manga(let syncID):
            guard let fetched = try await client.getBounded(key: Episode.mangaKey(syncID), maxBytes: Episode.limit)
            else { return nil }
            episode = try Episode(fetched.body, syncID: syncID)
            data = fetched.body
        case let .video(movieID, fingerprint, revision):
            let japanese: String, translated: String
            if let revision {
                (japanese, translated) = (revision.japanese, revision.translated)
            } else {
                guard let pair = try await legacyRevision(movieID: movieID, file: file, config: config, client: client)
                else { return nil }
                (japanese, translated) = pair
            }
            let source = root.appending(path: "Subtitles").appending(path: fingerprint + ".srt")
            guard await current(config), ContentHash.data(try read(source, limit: BookSyncVideo.textLimit)) == japanese,
                  let fetched = try await client.getBounded(key: Episode.key(translated), maxBytes: Episode.limit)
            else { return nil }
            episode = try Episode(fetched.body, japanese: japanese, translated: translated)
            data = try PropertyListEncoder().encode(Record(japanese: japanese, translated: translated, data: fetched.body))
        }
        guard await current(config) else { throw CancellationError() }
        let articles = try await library(episode.library, beside: file, config: config, client: client)
        let notes = try VideoGrammarNotes(episode, library: articles)
        guard await current(config) else { throw CancellationError() }
        try write(data, to: file)
        lastEpisode = (file, notes)
        return notes
    }

    /// Concurrent installs share a single library transfer. Reopening Study need not make
    /// another request for each line, even for episodes without a companion file.
    func refresh(_ config: HttpSyncConfig, for subject: Subject, client: any HttpSyncKvTransport,
                 force: Bool = false) async -> VideoGrammarNotes? {
        guard let url = file(config, subject), await current(config) else { return nil }
        if let pending = episodeLoads[url] { return await pending.value }
        if !force, let next = nextCheck[url], next > .now {
            return cached(config, for: subject)
        }
        let task = Task<VideoGrammarNotes?, Never> {
            do {
                let notes = try await fetch(subject, config: config, file: url, client: client)
                nextCheck[url] = Date.now.addingTimeInterval(notes == nil ? 600 : 21_600)
                if let notes { return notes }
            } catch {
                nextCheck[url] = Date.now.addingTimeInterval(60)
            }
            return cached(config, for: subject)
        }
        episodeLoads[url] = task
        defer { episodeLoads[url] = nil }
        return await task.value
    }

    /// A first sync can install dozens of volumes. Limit speculative reads to one at a
    /// time while allowing a foreground tap to fetch its own index immediately.
    func prefetchManga(_ syncID: String, config: HttpSyncConfig) async {
        let subject = Subject.manga(syncID: syncID)
        guard file(config, subject) != nil, !queued.contains(where: { $0 == (config, subject) }) else { return }
        queued.append((config, subject))
        guard queued.count == 1 else { return }
        while let (session, next) = queued.first {
            if await current(session) {
                let client = HttpSyncKvClient(baseURL: session.baseURL, bearerToken: session.token)
                _ = await refresh(session, for: next, client: client, force: true)
            }
            queued.removeFirst()
        }
    }
}
