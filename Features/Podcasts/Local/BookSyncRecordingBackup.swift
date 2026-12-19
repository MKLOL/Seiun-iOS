import Foundation

/// Keeps recordings in the reader's library account through the book sync key/value API.
///
/// Keys, all under `recordings/<id>/`: `audio.<ext>`, `transcript.json` when there is one, and
/// `meta.json`. The description is written last and removed first, so a recording is listed
/// only while its audio is complete. Other sync lanes filter by their own prefixes and ignore
/// these keys.
nonisolated struct BookSyncRecordingBackup: RecordingBackupStore {
    static let prefix = "recordings/"
    static let maximumMetaBytes = 16 * 1024
    private static let json = "application/json; charset=utf-8"

    /// The client reports transfer progress through a callback fixed when it is made, so each
    /// operation builds its own.
    let makeTransport: @Sendable (@escaping @Sendable (HttpSyncTransferSample) -> Void) -> any HttpSyncKvTransport

    init(config: HttpSyncConfig) {
        makeTransport = { HttpSyncKvClient(baseURL: config.baseURL, bearerToken: config.token, onTransfer: $0) }
    }
    init(transport: any HttpSyncKvTransport) {
        makeTransport = { _ in transport }
    }

    static func metaKey(_ id: String) -> String { prefix + id + "/meta.json" }
    static func transcriptKey(_ id: String) -> String { prefix + id + "/transcript.json" }
    static func audioKey(_ id: String, _ fileExtension: String) -> String { prefix + id + "/audio." + fileExtension }

    func list() async throws -> [RecordingBackupEntry] {
        let transport = makeTransport { _ in }
        var keys: [String: HttpSyncKvKeyMeta] = [:]
        try await transport.listAll(prefix: Self.prefix, since: nil) { keys[$0.key] = $0 }
        var entries: [RecordingBackupEntry] = []
        for key in keys.keys.sorted() where key.hasSuffix("/meta.json") {
            try Task.checkCancellation()
            let id = String(key.dropFirst(Self.prefix.count).dropLast("/meta.json".count))
            // One description this app cannot trust must not hide the reader's other backups.
            guard PodcastRules.validID(id), (keys[key]?.size ?? 0) <= Self.maximumMetaBytes,
                  let fetched = try await transport.getBounded(key: key, maxBytes: Self.maximumMetaBytes),
                  let meta = RecordingBackupCoding.decode(fetched.body), meta.id == id,
                  let audio = keys[Self.audioKey(id, meta.fileExtension)], (audio.size ?? 0) > 0 else { continue }
            // A server that reports no hash still has the transcript; it just cannot be compared.
            entries.append(RecordingBackupEntry(meta: meta, audioBytes: Int64(audio.size ?? 0),
                                                transcriptHash: keys[Self.transcriptKey(id)].map { $0.etag ?? "unknown" }))
        }
        return entries.sorted { $0.meta.addedAt > $1.meta.addedAt }
    }

    func upload(_ upload: RecordingBackupUpload, replacing existing: RecordingBackupEntry?,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        guard upload.meta.isUsable else { throw RecordingBackupError.invalid }
        let id = upload.meta.id, audioKey = Self.audioKey(id, upload.meta.fileExtension)
        let transport = makeTransport { sample in
            if sample.uploading, sample.key == audioKey, sample.total > 0 { progress(Double(sample.completed) / Double(sample.total)) }
        }
        let size = (try? upload.audio.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size > 0 else { throw RecordingBackupError.invalid }
        // A recording's audio never changes after it is added, so its size identifies it.
        if existing?.meta.fileExtension != upload.meta.fileExtension || existing?.audioBytes != size {
            _ = try await transport.putFile(key: audioKey, contentType: RecordingBackupCoding.contentType(upload.meta.fileExtension), fileURL: upload.audio)
        }
        progress(1)
        if let transcript = upload.transcript {
            if existing?.transcriptHash != RecordingBackupCoding.hash(transcript) {
                _ = try await transport.put(key: Self.transcriptKey(id), contentType: Self.json, body: transcript)
            }
        } else if existing?.transcriptHash != nil {
            try await transport.delete(key: Self.transcriptKey(id))
        }
        _ = try await transport.put(key: Self.metaKey(id), contentType: Self.json, body: RecordingBackupCoding.encode(upload.meta))
        if let existing, existing.meta.fileExtension != upload.meta.fileExtension {
            try? await transport.delete(key: Self.audioKey(id, existing.meta.fileExtension))
        }
    }

    func download(_ entry: RecordingBackupEntry, audioTo destination: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> Data? {
        let audioKey = Self.audioKey(entry.id, entry.meta.fileExtension)
        let transport = makeTransport { sample in
            if !sample.uploading, sample.key == audioKey, sample.total > 0 { progress(Double(sample.completed) / Double(sample.total)) }
        }
        guard try await transport.downloadToFile(key: audioKey, targetURL: destination) != nil else { throw RecordingBackupError.missing }
        let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else { throw RecordingBackupError.invalid }
        return try await transcript(entry, transport)
    }

    func transcript(_ entry: RecordingBackupEntry) async throws -> Data? {
        try await transcript(entry, makeTransport { _ in })
    }

    private func transcript(_ entry: RecordingBackupEntry, _ transport: any HttpSyncKvTransport) async throws -> Data? {
        guard entry.transcriptHash != nil else { return nil }
        return try await transport.getBounded(key: Self.transcriptKey(entry.id), maxBytes: PodcastTranscript.maximumBytes)?.body
    }

    func delete(_ id: String) async throws {
        guard PodcastRules.validID(id) else { return }
        let transport = makeTransport { _ in }
        var keys: [String] = []
        try await transport.listAll(prefix: Self.prefix + id + "/", since: nil) { keys.append($0.key) }
        let description = Self.metaKey(id)
        for key in [description] + keys.filter({ $0 != description }) { try await transport.delete(key: key) }
    }
}
