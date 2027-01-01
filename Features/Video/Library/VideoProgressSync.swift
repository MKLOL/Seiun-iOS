// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import UIKit
import ViewerCore

/// Written atomically with the movie positions. Never transfer one library's
/// pending edits to a new account, even if the same video exists in both.
nonisolated struct VideoProgressJournal: Codable {
    var owners: [String: String] = [:]
    var pending: [String: [String: VideoProgress]] = [:]
    // Acknowledged positions for inactive libraries. Older snapshots have no such entries.
    private var inactive: [String: [String: VideoProgress]]?

    func position(_ id: String, account: String) -> VideoProgress? {
        pending[account]?[id] ?? inactive?[account]?[id]
    }

    mutating func activate(_ account: String, id: String, replacing state: MovieState) {
        guard owners[id] != account else { return }
        if let previous = owners[id], pending[previous]?[id] == nil, let point = VideoProgress.saved(state) {
            if inactive == nil { inactive = [:] }
            inactive?[previous, default: [:]][id] = point
        }
        inactive?[account]?[id] = nil
        owners[id] = account
    }
}

@MainActor final class VideoProgressSync {
    let iCloud: ICloudVideoPositions
    private let connection: @MainActor () -> HttpSyncConfig?
    private let transport: @MainActor (HttpSyncConfig) -> any HttpSyncKvTransport
    private let onUnauthorized: @MainActor (HttpSyncConfig) -> Void
    private var uploads: [String: Task<Void, Error>] = [:]
    private var pollTask: Task<Void, Never>?
    private var cached: [String: (etag: String, point: VideoProgress?)] = [:]
    private var cacheAccount: String?

    init(iCloud: ICloudVideoPositions = ICloudVideoPositions(),
         connection: @escaping @MainActor () -> HttpSyncConfig? = { nil },
         transport: @escaping @MainActor (HttpSyncConfig) -> any HttpSyncKvTransport = {
             HttpSyncKvClient(baseURL: $0.baseURL, bearerToken: $0.token)
         },
         onUnauthorized: @escaping @MainActor (HttpSyncConfig) -> Void = {
             HttpSyncSettingsStore.shared.rejectIfUnauthorized(401, for: $0)
         }) {
        self.iCloud = iCloud
        self.connection = connection
        self.transport = transport
        self.onUnauthorized = onUnauthorized
    }

    var config: HttpSyncConfig? {
        guard let config = connection(), config.isConfigured else { return nil }
        return config
    }

    /// Use the existing Book Sync metadata poll without starting a second polling loop.
    func poll(_ library: VideoLibraryStore, listing: [String: HttpSyncKvKeyMeta], config: HttpSyncConfig) {
        guard pollTask == nil, self.config == config else { return }
        pollTask = Task {
            defer { pollTask = nil }
            _ = await reconcile(library, listing: listing, config: config)
        }
    }

    private final class OpenGate {
        var continuation: CheckedContinuation<Void, Never>?
        func finish() {
            continuation?.resume()
            continuation = nil
        }
    }

    /// Never hold offline playback hostage to a network request that ignores cancellation.
    /// The pull can only update the durable library. No callback seeks a running player.
    func beforeOpening(_ library: VideoLibraryStore, id: String, budget: Duration = .milliseconds(1500)) async {
        let config = self.config
        let cloud = iCloud.sync(library, id: id)
        guard config != nil || cloud != nil else { return }
        let gate = OpenGate()
        await withCheckedContinuation { continuation in
            gate.continuation = continuation
            let pull = Task {
                if let config { _ = await reconcile(library, id: id, config: config, waitForUpload: false) }
                // Both providers share one playback-start budget. A slow iCloud
                // response may update the shelf later, never a running player.
                await cloud?.value
                gate.finish()
            }
            Task {
                try? await Task.sleep(for: budget)
                pull.cancel()
                gate.finish()
            }
        }
    }

    func refresh(_ library: VideoLibraryStore, id: String? = nil) async {
        // Explicit background refresh can wait for Book Sync first. This
        // includes a newer Book Sync rewind in the same iCloud pass. Opening
        // the player instead starts both requests concurrently under its cap.
        if let config { _ = await reconcile(library, id: id, config: config) }
        await iCloud.sync(library, id: id)?.value
    }

    func reconcile(_ library: VideoLibraryStore, id: String? = nil,
                   listing: [String: HttpSyncKvKeyMeta]? = nil, config: HttpSyncConfig, waitForUpload: Bool = true) async -> [String] {
        guard self.config == config, !library.writesBlocked else { return [] }
        let account = config.account
        let pending = library.progressJournal.pending[account] ?? [:]
        let ids = id.map { Set([$0]) } ?? Set(library.movies.map(\.id)).union(pending.keys)
        guard !ids.isEmpty else { return [] }
        if cacheAccount != account { cached = [:]; cacheAccount = account }
        let client = transport(config)
        var newBookPosition = false
        defer {
            // Metadata polls also pass here. Never trigger iCloud for an
            // unchanged listing, and never wait for Apple from a Book Sync job.
            if waitForUpload, newBookPosition, self.config == config, !Task.isCancelled {
                iCloud.sync(library, id: id)
            }
        }
        var failed = false
        do {
            var grouped: [String: [HttpSyncKvKeyMeta]] = [:]
            func consider(_ meta: HttpSyncKvKeyMeta) {
                guard let movie = VideoProgress.movieID(meta.key), ids.contains(movie),
                      (meta.size ?? 0) <= VideoProgress.maximumBytes else { return }
                grouped[movie, default: []].append(meta)
            }
            if let listing {
                for meta in listing.values where meta.key.hasPrefix(VideoProgress.prefix) { consider(meta) }
            } else {
                let prefix = VideoProgress.prefix + (id.map { $0 + "/" } ?? "")
                try await client.listAll(prefix: prefix, since: nil, handle: consider)
            }
            for movie in ids where PodcastRules.validID(movie) {
                guard self.config == config, !Task.isCancelled else { return [] }
                var latest: VideoProgress?
                do {
                    for meta in grouped[movie] ?? [] {
                        guard self.config == config, !Task.isCancelled else { return [] }
                        let point: VideoProgress?
                        if let entry = cached[meta.key], entry.etag == meta.etag {
                            point = entry.point
                        } else {
                            guard let response = try await client.getBounded(key: meta.key, maxBytes: VideoProgress.maximumBytes),
                                  self.config == config else { continue }
                            point = try? JSONDecoder().decode(VideoProgress.self, from: response.body)
                            if !response.etag.isEmpty { cached[meta.key] = (response.etag, point) }
                        }
                        if let point, point.valid(), latest.map({ $0 < point }) ?? true { latest = point }
                    }
                    guard self.config == config, !Task.isCancelled else { return [] }
                    let previous = iCloud.enabled ? library.positionForCloud(movie, book: account) : nil
                    try library.mergeProgress(latest, id: movie, account: account)
                    if iCloud.enabled, previous != library.positionForCloud(movie, book: account) { newBookPosition = true }
                    if waitForUpload { try await upload(library, id: movie, config: config) }
                    else { flush(library, id: movie) }
                } catch {
                    // A bad record affects one movie. A revoked token or a lost
                    // connection affects the whole queue, including pending writes.
                    if httpSyncIsCutOff(error) { throw error }
                    failed = true
                }
            }
        } catch {
            if Task.isCancelled || self.config != config { return [] }
            if (error as? HttpSyncError)?.statusCode == 401 { onUnauthorized(config) }
            failed = true
        }
        return failed ? ["Could not sync video playback positions."] : []
    }

    @discardableResult func flush(_ library: VideoLibraryStore, id: String, includeCloud: Bool = true) -> Task<Void, Never>? {
        let cloud = includeCloud ? iCloud.sync(library, id: id, flush: true) : nil
        let uploadConfig = config.flatMap { library.progressJournal.pending[$0.account]?[id] != nil ? $0 : nil }
        guard uploadConfig != nil || cloud != nil else { return nil }
        var lease = UIBackgroundTaskIdentifier.invalid
        lease = UIApplication.shared.beginBackgroundTask(withName: "Save video position") {
            if lease != .invalid { UIApplication.shared.endBackgroundTask(lease); lease = .invalid }
        }
        return Task {
            defer { if lease != .invalid { UIApplication.shared.endBackgroundTask(lease) } }
            // Failed uploads remain in the library snapshot for a later foreground sync.
            if let uploadConfig { try? await upload(library, id: id, config: uploadConfig) }
            await cloud?.value
        }
    }

    private func upload(_ library: VideoLibraryStore, id: String, config: HttpSyncConfig) async throws {
        guard PodcastRules.validID(id) else { return }
        let account = config.account
        guard library.progressJournal.pending[account]?[id] != nil else { return }
        let key = VideoProgress.prefix + id + "/" + library.progressWriter + ".json"
        // A late PUT of an earlier pause must not replace the final position.
        while let previous = uploads[key] { _ = await previous.result }
        guard self.config == config, !Task.isCancelled,
              let point = library.progressJournal.pending[account]?[id], point.valid() else { return }
        let task = Task {
            defer { uploads[key] = nil }
            guard self.config == config else { return }
            let body = try JSONEncoder().encode(point)
            let reply: HttpSyncKvWriteResponse
            do {
                reply = try await transport(config).put(key: key, contentType: "application/json", body: body)
            } catch let error as HttpSyncError where error.statusCode == 401 {
                // Pause and background saves bypass reconcile. Disconnect before
                // the next queued checkpoint wakes up and retries the same token.
                if self.config == config { onUnauthorized(config) }
                throw error
            }
            guard reply.key == key, reply.size == body.count, let etag = reply.etag, etag == "sha256:" + ContentHash.data(body) else {
                throw VideoTransferError.invalid
            }
            guard self.config == config else { return }
            cached[key] = (etag, point)
            try library.acknowledgeProgress(point, id: id, account: account)
        }
        uploads[key] = task
        try await task.value
    }
}
