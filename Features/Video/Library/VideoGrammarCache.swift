// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import ViewerCore

/// An optional companion to the normal video transfer. No network request here is a prerequisite
/// for installing, playing or studying a video. The disk layout belongs to this device only.
actor VideoGrammarCache {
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

    init(root: URL, current: @escaping @MainActor @Sendable (HttpSyncConfig) -> Bool = {
        HttpSyncSettingsStore.shared.currentConfig() == $0
    }) {
        self.root = root
        self.current = current
    }

    private func file(_ config: HttpSyncConfig, movieID: String, fingerprint: String) -> URL? {
        guard config.isConfigured, PodcastRules.validID(movieID), PodcastRules.validID(fingerprint) else { return nil }
        return root.appending(path: "GrammarLessons").appending(path: config.account)
            .appending(path: ContentHash.text(movieID + "|" + fingerprint) + ".plist")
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

    func cached(_ config: HttpSyncConfig, movieID: String, fingerprint: String) -> VideoGrammarNotes? {
        guard let url = file(config, movieID: movieID, fingerprint: fingerprint) else { return nil }
        if let lastEpisode, lastEpisode.url == url { return lastEpisode.notes }
        do {
            let data = try read(url, limit: Episode.limit + 1024)
            let record = try PropertyListDecoder().decode(Record.self, from: data)
            let episode = try Episode(record.data, japanese: record.japanese, translated: record.translated)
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

    /// Installed copies from older versions kept the translation by cue, not the original SRT
    /// bytes. Use only the matching catalogue record, without fetching any movie or SRT parts.
    private func fetch(_ entry: BookSyncVideo?, config: HttpSyncConfig, movieID: String, fingerprint: String,
                       file: URL, client: any HttpSyncKvTransport) async throws -> VideoGrammarNotes? {
        let item: BookSyncVideo
        if let entry {
            item = entry
        } else {
            let key = BookSyncVideo.index + movieID + "/entry.json"
            guard let fetched = try await client.getBounded(key: key, maxBytes: BookSyncVideo.indexLimit)
            else { return nil }
            item = try JSONDecoder().decode(BookSyncVideo.self, from: fetched.body)
        }
        guard item.isValid, item.id == movieID, await current(config) else { return nil }
        let source = root.appending(path: "Subtitles").appending(path: fingerprint + ".srt")
        guard ContentHash.data(try read(source, limit: BookSyncVideo.textLimit)) == item.japanese,
              let fetched = try await client.getBounded(key: Episode.key(item.translated), maxBytes: Episode.limit)
        else { return nil }
        let episode = try Episode(fetched.body, japanese: item.japanese, translated: item.translated)
        guard await current(config) else { throw CancellationError() }
        let articles = try await library(episode.library, beside: file, config: config, client: client)
        let notes = try VideoGrammarNotes(episode, library: articles)
        let record = Record(japanese: item.japanese, translated: item.translated, data: fetched.body)
        guard await current(config) else { throw CancellationError() }
        try write(PropertyListEncoder().encode(record), to: file)
        lastEpisode = (file, notes)
        return notes
    }

    /// Concurrent installs share a single library transfer. Reopening Study need not make
    /// another request for each line, even for episodes without a companion file.
    func refresh(_ config: HttpSyncConfig, movieID: String, fingerprint: String,
                 entry: BookSyncVideo? = nil, client: any HttpSyncKvTransport) async -> VideoGrammarNotes? {
        guard let url = file(config, movieID: movieID, fingerprint: fingerprint), await current(config) else { return nil }
        if let pending = episodeLoads[url] { return await pending.value }
        if entry == nil, let next = nextCheck[url], next > .now {
            return cached(config, movieID: movieID, fingerprint: fingerprint)
        }
        let task = Task<VideoGrammarNotes?, Never> {
            do {
                let notes = try await fetch(entry, config: config, movieID: movieID, fingerprint: fingerprint,
                                            file: url, client: client)
                nextCheck[url] = Date.now.addingTimeInterval(notes == nil ? 600 : 21_600)
                if let notes { return notes }
            } catch {
                nextCheck[url] = Date.now.addingTimeInterval(60)
            }
            return cached(config, movieID: movieID, fingerprint: fingerprint)
        }
        episodeLoads[url] = task
        defer { episodeLoads[url] = nil }
        return await task.value
    }
}
