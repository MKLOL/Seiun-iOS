import CryptoKit
import Foundation

/// What is written beside a backed-up recording so another device can list and restore it.
nonisolated struct RecordingBackupMeta: Codable, Equatable, Sendable {
    var version = 1
    var id: String
    var title: String
    var addedAt: Date
    var durationSeconds: Double
    var fileExtension: String

    /// Nothing from a backup is trusted before it names a recording this app could have made.
    var isUsable: Bool {
        version == 1 && PodcastRules.validID(id) && LocalPodcastLibrary.audioExtensions.contains(fileExtension)
            && durationSeconds >= 0 && Int(exactly: durationSeconds.rounded()) != nil && PodcastRules.display(title) != nil
    }
}

/// A recording as its backup reports it.
nonisolated struct RecordingBackupEntry: Equatable, Identifiable, Sendable {
    var meta: RecordingBackupMeta
    var audioBytes: Int64
    /// `sha256:<hex>` of the transcript file; nil when the backup has no transcript.
    var transcriptHash: String?
    /// The audio ETag on Book Sync or the change tag of the whole record on iCloud.
    /// Immediately after an upload we may have only the fields we just sent.
    var revision: String? = nil
    var id: String { meta.id }

    func checkReviewedCopy(_ current: RecordingBackupEntry?) throws {
        guard let current, current.id == id, current.meta.version == meta.version,
              current.meta.title == meta.title, current.meta.fileExtension == meta.fileExtension,
              current.meta.durationSeconds == meta.durationSeconds,
              // Book Sync serializes addedAt to whole seconds. The locally
              // synthesized entry after upload retains the original fraction.
              abs(current.meta.addedAt.timeIntervalSince(meta.addedAt)) < 1,
              current.audioBytes == audioBytes, current.transcriptHash == transcriptHash,
              revision == nil || revision == current.revision else {
            throw RecordingBackupError.changed
        }
    }
}

nonisolated struct RecordingBackupUpload: Sendable {
    var meta: RecordingBackupMeta
    var audio: URL
    var transcript: Data?

    /// An explicit update may replace the title the reader saw, never an unseen rename.
    func checkRemoteTitle(_ title: String?, replacing existing: RecordingBackupEntry?) throws {
        guard let title, title == meta.title || title == existing?.meta.title else {
            throw RecordingBackupError.changed
        }
    }
}

nonisolated enum RecordingBackupError: LocalizedError, Equatable {
    case signedOut, unavailable, missing, invalid, storageFull, tooLarge, unreadableTranscript, changed, localChange
    var errorDescription: String? {
        switch self {
        case .signedOut: "Sign in to iCloud in Settings to back up recordings."
        case .unavailable: "The backup could not be reached. Try again."
        case .missing: "This backup is no longer there."
        case .unreadableTranscript: "Could not read this recording’s transcript. Your backup was left unchanged."
        case .changed: "The backup changed on another device. Pull to refresh and try again."
        case .localChange: "This recording changed while downloading. Your local edits were kept."
        case .invalid: "The backup is damaged and could not be restored."
        case .storageFull: "There is not enough storage for this recording."
        case .tooLarge: "This recording is too large for iCloud backup (250 MB limit)."
        }
    }
}

/// Somewhere the reader's recordings can be kept off the device: their library account, or
/// their own iCloud when no account is connected.
nonisolated protocol RecordingBackupStore: Sendable {
    func list() async throws -> [RecordingBackupEntry]
    /// `existing` is what the store already holds for this recording, so unchanged parts are
    /// not sent again.
    func upload(_ upload: RecordingBackupUpload, replacing existing: RecordingBackupEntry?,
                progress: @escaping @Sendable (Double) -> Void) async throws
    /// Writes the audio to `destination` and returns the transcript, if the backup has one.
    func download(_ entry: RecordingBackupEntry, audioTo destination: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> Data?
    /// The backup's transcript alone, for a device that already has the audio.
    func transcript(_ entry: RecordingBackupEntry) async throws -> Data?
    func delete(_ entry: RecordingBackupEntry) async throws
}

nonisolated enum RecordingBackupCoding {
    static func hash(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    static func encode(_ meta: RecordingBackupMeta) throws -> Data {
        let encoder = PodcastRules.encoder(); encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(meta)
    }
    static func decode(_ data: Data) -> RecordingBackupMeta? {
        let decoder = PodcastRules.decoder(); decoder.dateDecodingStrategy = .iso8601
        guard let meta = try? decoder.decode(RecordingBackupMeta.self, from: data), meta.isUsable else { return nil }
        return meta
    }
    static func contentType(_ fileExtension: String) -> String {
        switch fileExtension {
        case "mp3": "audio/mpeg"
        case "m4a", "m4b": "audio/mp4"
        case "aac": "audio/aac"
        case "wav": "audio/wav"
        case "aif", "aiff": "audio/aiff"
        case "flac": "audio/flac"
        default: "application/octet-stream"
        }
    }
}
