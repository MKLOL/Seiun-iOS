// SPDX-License-Identifier: GPL-3.0-or-later
import Observation
import UIKit
import ViewerCore

/// Lifetime belongs to the library. Dismissing Book Sync only stops its catalogue request.
/// Download intent and verified parts survive a relaunch. Uploads always require an explicit tap.
@MainActor @Observable final class VideoTransfers {
    struct Job: Identifiable {
        let id: UUID
        enum Action {
            case download(BookSyncVideo)
            case upload(LocalMovie, VideoEpisode)
        }
        let action: Action
        var movieID: String {
            switch action {
            case .download(let entry): entry.id
            case .upload(let movie, _): movie.id
            }
        }
        var title: String {
            switch action {
            case .download(let entry): entry.title
            case .upload(let movie, _): movie.title
            }
        }
    }

    private struct Pending: Codable {
        let id: UUID
        let entry: BookSyncVideo
        let account: String
    }

    private(set) var jobs: [Job] = []
    /// Downloads that a lost connection or a busy server interrupted. They keep their finished parts
    /// and go on when the app comes back, the list is refreshed or another transfer is started.
    private(set) var waiting = Set<UUID>()
    private(set) var fraction = 0.0
    private(set) var failures: [String: String] = [:]
    private(set) var remote: [BookSyncVideo] = [] {
        didSet { VideoNames.learn(remote, from: .bookSync) }
    }
    private(set) var missing = Set<String>()
    private var history: (points: [String: VideoProgress], failed: Set<String>)?
    var historyReady: Bool { history != nil }

    func suggestion(in items: [BookSyncVideo], installed: Set<String>, library: VideoLibraryStore) -> BookSyncVideo? {
        guard let history else { return nil }
        return library.suggestedEpisode(in: items, installed: installed, watched: history.points, failed: history.failed)
    }

    private(set) var loaded = false
    private(set) var refreshing = false
    private(set) var listingError: String?
    @ObservationIgnored private var listingID: UUID?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var config: HttpSyncConfig?
    typealias Client = (HttpSyncConfig, @escaping @Sendable (HttpSyncTransferSample) -> Void) -> any HttpSyncKvTransport
    private let connection: () -> HttpSyncConfig
    private let clientFor: Client

    init(connection: @escaping () -> HttpSyncConfig = { HttpSyncSettingsStore.shared.currentConfig() },
         clientFor: @escaping Client = { config, report in
             HttpSyncKvClient(baseURL: config.baseURL, bearerToken: config.token, onTransfer: report)
         }) {
        self.connection = connection
        self.clientFor = clientFor
    }

    private static func directory(_ root: URL) -> URL {
        root.appendingPathComponent("BookSyncDownloads", isDirectory: true)
    }

    /// Avoid loading the video database on a cold launch unless a download needs attention.
    static func reconnectIfNeeded() {
        if let library = VideoLibraryStore.existing {
            library.videoTransfers.connect(library)
        } else if let root = try? VideoFiles.directory(),
                  FileManager.default.fileExists(atPath: directory(root).appendingPathComponent("queue.json").path) {
            VideoLibraryStore.shared.videoTransfers.connect(.shared)
        }
    }

    func connect(_ library: VideoLibraryStore) {
        guard !HttpSyncSettingsStore.shared.isKeychainLocked else { return }
        let current = connection()
        guard current != config else { resume(library); return }
        worker?.cancel()
        worker = nil
        listingID = nil
        refreshing = false
        loaded = false
        listingError = nil
        remote = []
        missing = []
        history = nil
        failures = [:]
        jobs = []
        waiting = []
        let firstConnection = config == nil
        config = current
        let folder = Self.directory(library.root)
        let url = folder.appendingPathComponent("queue.json")
        if firstConnection, let data = try? Data(contentsOf: url), let pending = try? JSONDecoder().decode([Pending].self, from: data) {
            var seen = Set<String>()
            for task in pending where current.isConfigured && task.account == current.account &&
                task.entry.isValid && seen.insert(task.entry.id).inserted {
                jobs.append(Job(id: task.id, action: .download(task.entry)))
            }
        }
        let keep = Set(jobs.map { $0.id.uuidString })
        for path in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            if UUID(uuidString: path.lastPathComponent) != nil, !keep.contains(path.lastPathComponent) {
                try? FileManager.default.removeItem(at: path)
            }
        }
        if jobs.isEmpty { try? FileManager.default.removeItem(at: url) }
        startNext(library)
    }

    private func persist(_ library: VideoLibraryStore) throws {
        guard let config else { return }
        let pending = jobs.compactMap { job -> Pending? in
            guard case .download(let entry) = job.action else { return nil }
            return Pending(id: job.id, entry: entry, account: config.account)
        }
        var folder = Self.directory(library.root)
        let url = folder.appendingPathComponent("queue.json")
        if pending.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try JSONEncoder().encode(pending).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func refresh(_ library: VideoLibraryStore) async {
        connect(library)
        guard let config, config.isConfigured else { return }
        let id = UUID()
        listingID = id
        refreshing = true
        // A stale checkpoint is not a safe recommendation when this refresh fails.
        history = nil
        listingError = nil
        defer { if listingID == id { refreshing = false } }
        let client = clientFor(config) { _ in }
        let store = BookSyncVideoStore(transport: client, account: config.account)
        do {
            let entries = try await store.list()
            var copies: [LocalMovie]
            var missingCopies: Set<String>
            repeat {
                copies = library.movies
                missingCopies = await VideoLibraryStore.missingCopies(in: copies, root: library.root)
                try Task.checkCancellation()
            } while copies.map(\.localVideoFile) != library.movies.map(\.localVideoFile)
            guard listingID == id, connection() == config, !Task.isCancelled else { return }
            remote = entries
            missing = missingCopies
            loaded = true
            try library.applyEpisodes(entries)
            let history = try await store.watched(entries)
            guard listingID == id, connection() == config, !Task.isCancelled else { return }
            self.history = history
        } catch {
            guard listingID == id, connection() == config, !Task.isCancelled else { return }
            listingError = message(error, config)
        }
    }

    func enqueue(_ action: Job.Action, in library: VideoLibraryStore) {
        let job = Job(id: UUID(), action: action)
        guard let config, config.isConfigured, connection() == config,
              !jobs.contains(where: { $0.movieID == job.movieID }) else { return }
        failures[job.movieID] = nil
        waiting = []
        jobs.append(job)
        if case .download = action {
            do { try persist(library) }
            catch {
                jobs.removeLast()
                failures[job.movieID] = message(error, config)
                return
            }
        }
        startNext(library)
    }

    /// Tries the interrupted downloads again.
    func resume(_ library: VideoLibraryStore) {
        guard !waiting.isEmpty else { return }
        waiting = []
        startNext(library)
    }

    func cancel(_ job: Job, in library: VideoLibraryStore) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        if index == 0 {
            worker?.cancel()
            worker = nil
        }
        jobs.remove(at: index)
        if waiting.remove(job.id) != nil { failures[job.movieID] = nil }
        try? persist(library)
        try? FileManager.default.removeItem(at: Self.directory(library.root).appendingPathComponent(job.id.uuidString))
        startNext(library)
    }

    private func startNext(_ library: VideoLibraryStore) {
        // Interrupted downloads are at the end. When one is first, there is nothing else to do.
        guard worker == nil, let job = jobs.first, !waiting.contains(job.id),
              let config, config == connection() else { return }
        fraction = 0
        failures[job.movieID] = nil
        worker = Task {
            var lease = UIBackgroundTaskIdentifier.invalid
            lease = UIApplication.shared.beginBackgroundTask(withName: "Video transfer") {
                if lease != .invalid { UIApplication.shared.endBackgroundTask(lease); lease = .invalid }
            }
            defer { if lease != .invalid { UIApplication.shared.endBackgroundTask(lease) } }
            let report: BookSyncVideoStore.Progress = { [weak owner = self] value in
                guard let owner else { return }
                Task { @MainActor in
                    guard owner.jobs.first?.id == job.id else { return }
                    owner.fraction = min(1, max(owner.fraction, value))
                }
            }
            let folder = Self.directory(library.root).appendingPathComponent(job.id.uuidString)
            var interrupted = false
            defer { if !interrupted { try? FileManager.default.removeItem(at: folder) } }
            let current = { self.jobs.first?.id == job.id && self.connection() == config }
            do {
                try Task.checkCancellation()
                switch job.action {
                case .download(let entry):
                    // The copy may have been imported while queued, or committed just before
                    // process termination. A restored index with absent media still needs repair.
                    if let local = library.movies.first(where: { $0.id == entry.id }),
                       await VideoLibraryStore.missingCopies(in: [local], root: library.root).isEmpty {
                        missing.remove(entry.id)
                        break
                    }
                    guard current() else { throw CancellationError() }
                    let throttle = HttpSyncProgressThrottle()
                    let client = clientFor(config) { sample in
                        if throttle.shouldPublish(sample), let value = entry.downloadFraction(sample) { report(value) }
                    }
                    let store = BookSyncVideoStore(transport: client)
                    let download = try await store.download(entry, to: folder, progress: report)
                    try await library.install(download, account: config.account, isCurrent: current)
                    missing.remove(entry.id)
                    // Optional notes never hold the queue open or turn a good video into a failed transfer.
                    if let movie = library.movies.first(where: { $0.id == entry.id }),
                       let revision = movie.grammarRevision, let fingerprint = library.states[entry.id]?.subtitleHash.value {
                        // A media-only repair may have kept an older local track and translation.
                        let subject = VideoGrammarCache.Subject.video(movieID: movie.id,
                            fingerprint: fingerprint, revision: revision)
                        Task(priority: .utility) {
                            guard connection() == config else { return }
                            _ = await library.grammar.refresh(config, for: subject, client: clientFor(config) { _ in })
                        }
                    }
                case .upload(let movie, let episode):
                    let files = try await library.transferSource(for: movie)
                    guard current() else { throw CancellationError() }
                    let client = clientFor(config) { _ in }
                    let entry = try await BookSyncVideoStore(transport: client).upload(files, episode: episode, progress: report)
                    guard current() else { throw CancellationError() }
                    // A list started before publication must not remove the new entry.
                    listingID = nil
                    refreshing = false
                    remote.removeAll { $0.id == entry.id }
                    remote.append(entry)
                    try library.assignEpisode(entry, to: movie)
                }
                Task {
                    guard connection() == config else { return }
                    await library.progressSync.refresh(library, id: job.movieID)
                }
            } catch {
                if current() {
                    if case .download = job.action, Self.canContinueLater(error) {
                        interrupted = true
                        failures[job.movieID] = message(error, config)
                    } else if case .upload = job.action, let explanation = Self.uploadStorageIssue(error) {
                        failures[job.movieID] = explanation
                    } else {
                        failures[job.movieID] = message(error, config)
                    }
                } else if connection() != config { connect(library) }
            }
            guard jobs.first?.id == job.id else { return }
            jobs.removeFirst()
            if interrupted {
                jobs.append(job)
                waiting.insert(job.id)
            }
            worker = nil
            try? persist(library)
            startNext(library)
        }
    }

    /// Whether the same download can succeed as it is: without a connection, or with a server that
    /// is busy or down. Anything else needs the user first.
    private static func canContinueLater(_ error: Error) -> Bool {
        guard let error = error as? HttpSyncError else { return (error as NSError).domain == NSURLErrorDomain }
        guard let status = error.statusCode else { return true } // the server gave no answer
        return status == 408 || status == 429 || status >= 500
    }

    static func uploadStorageIssue(_ error: Error) -> String? {
        guard (error as? HttpSyncError)?.statusCode == 507 else { return nil }
        return "Book Sync ran out of space. Saved parts may still count toward your limit. Remove unused files in the KV store on the Book Sync website and upload again to resume."
    }

    private func message(_ error: Error, _ config: HttpSyncConfig) -> String {
        HttpSyncSettingsStore.shared.rejectIfUnauthorized((error as? HttpSyncError)?.statusCode, for: config)
        return error.localizedDescription.replacingOccurrences(of: config.token, with: "••••")
    }
}
