import CloudKit
import Combine
import Foundation
import Observation

/// Backs up the reader's recordings and restores them on another device. Recordings go to the
/// reader's library account when one is connected and to their own iCloud otherwise. Nothing
/// is sent until the reader asks for a particular recording to be backed up.
@Observable @MainActor final class LocalPodcastBackups {
    static let shared = LocalPodcastBackups()

    enum Destination: Equatable {
        case library, iCloud
        var name: String { self == .library ? "your library" : "iCloud" }
    }
    enum Activity: Equatable { case uploading(Double), downloading(Double), removing }
    /// `differs`: the title or transcript here is not the one in the backup. Which is newer
    /// is the reader's call, so nothing is overwritten in either direction without them.
    enum Status: Equatable { case notBackedUp, backedUp, differs }
    typealias Source = (store: any RecordingBackupStore, destination: Destination, scope: String)

    /// What the backup holds, by recording id.
    private(set) var remote: [String: RecordingBackupEntry] = [:]
    private(set) var activity: [String: Activity] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var listError: String?
    private let library: LocalPodcastLibrary
    private let selectedStore: @MainActor () -> Source
    // Refresh resolves a stale-backup conflict, but cannot fix e.g. an unreadable local transcript.
    private var conflicts: [String: UUID] = [:]
    private var cloudGeneration = 0
    private var listingGeneration: UInt64 = 0
    @ObservationIgnored private var accountObserver: AnyCancellable?
    private static let iCloud = ICloudRecordingBackup()
    /// Whose backup `remote` describes. Connecting or leaving an account changes it.
    private var scope: String?
    private var tasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]

    init(library: LocalPodcastLibrary? = nil, notifications: NotificationCenter = .default,
         source: (@MainActor () -> Source)? = nil) {
        self.library = library ?? .shared
        selectedStore = source ?? {
            let config = HttpSyncSettingsStore.shared.currentConfig()
            if config.isConfigured {
                return (BookSyncRecordingBackup(config: config), .library, config.account + ":" + String(config.generation))
            }
            return (Self.iCloud, .iCloud, "icloud")
        }
        // The private database keeps the same container ID across Apple Account changes.
        // Invalidate pending results immediately, even when the Podcasts tab is offscreen.
        let observer = notifications.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.cloudGeneration &+= 1
                self.adopt(self.source())
            }
        }
        accountObserver = AnyCancellable { notifications.removeObserver(observer) }
    }

    private func source() -> Source {
        var current = selectedStore()
        if current.destination == .iCloud { current.scope += ":\(cloudGeneration)" }
        return current
    }

    var destination: Destination { source().destination }
    /// The view refreshes the list when either the library or the Apple Account changes.
    var scopeKey: String { source().scope }
    var isIdle: Bool { tasks.isEmpty }

    /// Cancelling a removal cannot bring back an already deleted backup.
    func canDeleteLocal(_ id: String) -> Bool { activity[id] != .removing }

    /// Recordings that are in the backup and not on this device, newest first.
    var remoteOnly: [RecordingBackupEntry] {
        let local = Set(library.episodes.map(\.id))
        return remote.values.filter { !local.contains($0.id) }.sorted { $0.meta.addedAt > $1.meta.addedAt }
    }

    func status(_ id: String) -> Status {
        guard let entry = remote[id] else { return .notBackedUp }
        guard let meta = library.backupMeta(id) else { return .backedUp }
        return entry.meta.title == meta.title && entry.transcriptHash == library.transcriptHash(id) ? .backedUp : .differs
    }

    /// Whether taking the backup's copy would change anything here.
    func backupHasOtherCopy(_ id: String) -> Bool {
        guard let entry = remote[id], let meta = library.backupMeta(id) else { return false }
        return entry.meta.title != meta.title || (entry.transcriptHash != nil && entry.transcriptHash != library.transcriptHash(id))
    }

    private func adopt(_ current: Source) {
        guard scope != current.scope else { return }
        for entry in tasks.values { entry.task.cancel() }
        tasks = [:]; activity = [:]
        BookSyncRecordingBackup.clearCachedMetadata()
        scope = current.scope; remote = [:]; errors = [:]; conflicts = [:]; listError = nil
    }

    func refresh() async {
        let current = source()
        adopt(current)
        // An older listing can finish after a pull-to-refresh, upload or removal.
        listingGeneration &+= 1
        let version = listingGeneration
        let existingConflicts = conflicts
        func isCurrent() -> Bool {
            !Task.isCancelled && listingGeneration == version && source().scope == current.scope
        }
        do {
            let entries = try await current.store.list()
            guard isCurrent() else { return }
            remote = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            listError = nil
            // Do not dismiss a new failure that arrived after this listing started.
            for (id, token) in existingConflicts where tasks[id] == nil && conflicts[id] == token {
                errors[id] = nil
                conflicts[id] = nil
            }
        } catch is CancellationError {
        } catch RecordingBackupError.signedOut {
            // A reader who is not using iCloud simply has no backups; say so only when they ask for one.
            guard isCurrent() else { return }
            remote = [:]; listError = nil
        } catch {
            guard isCurrent() else { return }
            listError = Self.message(error, current.destination)
        }
    }

    func upload(_ id: String) {
        let current = source()
        adopt(current)
        guard activity[id] == nil, let meta = library.backupMeta(id), let audio = library.audioURL(id) else { return }
        let existing = remote[id]
        let size = (try? audio.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        run(id, .uploading(0), current) { [self] token in
            let transcript = try library.transcriptForBackup(id)
            try await current.store.upload(RecordingBackupUpload(meta: meta, audio: audio, transcript: transcript), replacing: existing) { fraction in
                Task { @MainActor in self.report(id, token: token, .uploading(fraction)) }
            }
            guard source().scope == current.scope, tasks[id]?.token == token else { return }
            listingGeneration &+= 1
            remote[id] = RecordingBackupEntry(meta: meta, audioBytes: size, transcriptHash: transcript.map(RecordingBackupCoding.hash))
        }
    }

    /// Fetches a recording that is in the backup and not on this device.
    func download(_ id: String) {
        let current = source()
        adopt(current)
        guard activity[id] == nil, let entry = remote[id], !library.episodes.contains(where: { $0.id == id }) else { return }
        run(id, .downloading(0), current) { [self] token in
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("recording-restore-" + UUID().uuidString + "." + entry.meta.fileExtension)
            defer { try? FileManager.default.removeItem(at: staged) }
            let transcript = try await current.store.download(entry, audioTo: staged) { fraction in
                Task { @MainActor in self.report(id, token: token, .downloading(fraction)) }
            }
            try Task.checkCancellation()
            guard source().scope == current.scope, tasks[id]?.token == token else { return }
            let bytes = try staged.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard bytes > 0, entry.audioBytes == Int64(bytes) else { throw RecordingBackupError.invalid }
            try library.restore(entry.meta, audio: staged, transcript: transcript)
        }
    }

    /// Takes the backup's title and transcript for a recording that is already on this device.
    func useBackup(_ id: String) {
        let current = source()
        adopt(current)
        guard activity[id] == nil, let entry = remote[id], let local = library.backupMeta(id) else { return }
        let version = library.transcriptRevision(id)
        run(id, .downloading(0), current) { [self] token in
            let transcript = try await current.store.transcript(entry)
            try Task.checkCancellation()
            guard source().scope == current.scope, tasks[id]?.token == token else { return }
            // The reader may have renamed the recording or a speech job may have
            // finished while the network request was in flight. Keep newer edits.
            guard library.backupMeta(id) == local, library.transcriptRevision(id) == version else {
                throw RecordingBackupError.localChange
            }
            try library.applyBackup(entry.meta, transcript: transcript)
        }
    }

    /// Removes the backup only. A copy on this device stays.
    func removeBackup(_ id: String) {
        let current = source()
        adopt(current)
        guard activity[id] == nil, let entry = remote[id] else { return }
        run(id, .removing, current) { [self] token in
            try await current.store.delete(entry)
            guard source().scope == current.scope, tasks[id]?.token == token else { return }
            listingGeneration &+= 1
            remote[id] = nil
        }
    }

    func cancel(_ id: String) {
        tasks[id]?.task.cancel()
        tasks[id] = nil
        activity[id] = nil
    }

    private func run(_ id: String, _ start: Activity, _ current: Source, _ work: @escaping @MainActor (UUID) async throws -> Void) {
        let token = UUID()
        errors[id] = nil
        conflicts[id] = nil
        activity[id] = start
        let task = Task {
            do {
                try Task.checkCancellation()
                if source().scope == current.scope { try await work(token) }
            }
            catch is CancellationError {}
            catch {
                if !Task.isCancelled, scope == current.scope, tasks[id]?.token == token {
                    errors[id] = Self.message(error, current.destination)
                    if error as? RecordingBackupError == .changed { conflicts[id] = token }
                }
            }
            if tasks[id]?.token == token {
                activity[id] = nil
                tasks[id] = nil
            }
        }
        tasks[id] = (token, task)
    }

    /// Progress hops to the main actor and can arrive after the transfer has finished or been replaced.
    private func report(_ id: String, token: UUID, _ update: Activity) {
        guard tasks[id]?.token == token else { return }
        switch (activity[id], update) {
        case (.uploading, .uploading), (.downloading, .downloading): activity[id] = update
        default: break
        }
    }

    /// Transport errors can carry addresses and paths; only this app's own wording is shown.
    private static func message(_ error: Error, _ destination: Destination) -> String {
        if let error = error as? RecordingBackupError, let text = error.errorDescription { return text }
        if let error = error as? LocalPodcastError, let text = error.errorDescription { return text }
        if let error = error as? HttpSyncError, [401, 403].contains(error.statusCode ?? 0) { return "Your library did not accept this device’s token." }
        if let error = error as? HttpSyncError, error.statusCode == 413 || error.statusCode == 507 { return RecordingBackupError.storageFull.errorDescription ?? "" }
        return destination == .library ? "Could not reach your library. Try again." : "Could not reach iCloud. Try again."
    }
}
