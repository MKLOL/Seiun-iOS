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
    private let cacheScope: String
    private let metaCache: MetaCache
    private static let sharedMetaCache = MetaCache()

    init(config: HttpSyncConfig) {
        makeTransport = { HttpSyncKvClient(baseURL: config.baseURL, bearerToken: config.token, onTransfer: $0) }
        cacheScope = PodcastRules.account(baseURL: config.baseURL, token: config.token)
        metaCache = Self.sharedMetaCache
    }
    init(transport: any HttpSyncKvTransport) {
        makeTransport = { _ in transport }
        cacheScope = "injected"
        metaCache = MetaCache()
    }

    static func clearCachedMetadata() { sharedMetaCache.clearAll() }

    static func metaKey(_ id: String) -> String { prefix + id + "/meta.json" }
    static func transcriptKey(_ id: String) -> String { prefix + id + "/transcript.json" }
    static func audioKey(_ id: String, _ fileExtension: String) -> String { prefix + id + "/audio." + fileExtension }

    func list() async throws -> [RecordingBackupEntry] {
        let transport = makeTransport { _ in }
        var keys: [String: HttpSyncKvKeyMeta] = [:]
        try await transport.listAll(prefix: Self.prefix, since: nil) { keys[$0.key] = $0 }
        var entries: [RecordingBackupEntry] = []
        var activeCacheKeys: Set<String> = []
        for key in keys.keys.sorted() where key.hasSuffix("/meta.json") {
            try Task.checkCancellation()
            let id = String(key.dropFirst(Self.prefix.count).dropLast("/meta.json".count))
            // One description this app cannot trust must not hide the reader's other backups.
            guard PodcastRules.validID(id), (keys[key]?.size ?? 0) <= Self.maximumMetaBytes else { continue }
            let cacheKey = cacheScope + "/" + key
            activeCacheKeys.insert(cacheKey)
            let listedEtag = keys[key]?.etag
            let meta: RecordingBackupMeta
            if let cached = metaCache.meta(for: cacheKey, etag: listedEtag) {
                meta = cached
            } else {
                let fetched: HttpSyncKvFetched?
                do {
                    fetched = try await transport.getBounded(key: key, maxBytes: Self.maximumMetaBytes)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as HttpSyncError where error.statusCode == nil && error.message.contains("size limit") {
                    // One oversized description must not hide the reader's other backups.
                    continue
                }
                guard let fetched, let decoded = RecordingBackupCoding.decode(fetched.body), decoded.id == id else { continue }
                meta = decoded
                let etag = fetched.etag.isEmpty ? listedEtag : fetched.etag
                metaCache.store(decoded, for: cacheKey, etag: etag)
            }
            guard meta.id == id,
                  let audio = keys[Self.audioKey(id, meta.fileExtension)], (audio.size ?? 0) > 0 else { continue }
            // A server that reports no hash still has the transcript; it just cannot be compared.
            entries.append(RecordingBackupEntry(meta: meta, audioBytes: Int64(audio.size ?? 0),
                                                transcriptHash: keys[Self.transcriptKey(id)].map { $0.etag ?? "unknown" },
                                                revision: audio.etag))
        }
        metaCache.prune(scopePrefix: cacheScope + "/", keeping: activeCacheKeys)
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
        // A second device can remove the backup while this one still displays it.
        // Check the actual files before reusing them, including on interrupted retries.
        var files: [String: HttpSyncKvKeyMeta] = [:]
        try await transport.listAll(prefix: Self.prefix + id + "/", since: nil) { files[$0.key] = $0 }
        try Task.checkCancellation()
        // Check the last published title before touching any of the component files.
        let metaKey = Self.metaKey(id)
        let cacheKey = cacheScope + "/" + metaKey
        if let remote = files[metaKey] {
            let current: RecordingBackupMeta
            if let cached = metaCache.meta(for: cacheKey, etag: remote.etag) {
                current = cached
            } else {
                guard let fetched = try await transport.getBounded(key: metaKey, maxBytes: Self.maximumMetaBytes),
                      let decoded = RecordingBackupCoding.decode(fetched.body), decoded.id == id,
                      fetched.etag.isEmpty || fetched.etag == remote.etag else { throw RecordingBackupError.changed }
                current = decoded
            }
            // Match list(): a description with no audio is invisible even after refreshing.
            // Let the reader repair it, still using the conditional write below.
            if (files[Self.audioKey(id, current.fileExtension)]?.size ?? 0) > 0 {
                try upload.checkRemoteTitle(current.title, replacing: existing)
            }
        }
        // A stale device must not overwrite or delete a transcript it never saw.
        // Unpublished files may be remnants of our own interrupted first upload.
        let transcriptKey = Self.transcriptKey(id)
        let nextHash = upload.transcript.map(RecordingBackupCoding.hash)
        if files[Self.metaKey(id)] != nil, let current = files[transcriptKey],
           current.etag != nextHash || nextHash == nil,
           existing?.transcriptHash != (current.etag ?? "unknown") {
            throw RecordingBackupError.changed
        }
        if files[audioKey]?.size != Int(size) {
            _ = try await transport.putFile(key: audioKey, contentType: RecordingBackupCoding.contentType(upload.meta.fileExtension), fileURL: upload.audio)
        }
        progress(1)
        try Task.checkCancellation()
        // A long audio transfer gives another device time to publish a different copy.
        // Compare the listed version at the server when writing each JSON file.
        func publish(_ key: String, _ body: Data) async throws -> HttpSyncKvWriteResponse {
            let condition: HttpSyncKvWriteCondition
            if let file = files[key] {
                guard let etag = file.etag else { throw RecordingBackupError.changed }
                condition = try .matching(etag)
            } else {
                condition = .absent
            }
            do {
                return try await transport.put(key: key, contentType: Self.json, body: body, condition: condition)
            } catch let error as HttpSyncError where error.statusCode == 412 {
                throw RecordingBackupError.changed
            }
        }
        if let transcript = upload.transcript {
            if files[transcriptKey]?.etag != nextHash {
                _ = try await publish(transcriptKey, transcript)
            }
        } else if let transcript = files[transcriptKey] {
            // A different device can transcribe the same recording after listAll.
            // Its title (and therefore the metadata ETag) can stay unchanged.
            guard let etag = transcript.etag else { throw RecordingBackupError.changed }
            do {
                try await transport.delete(key: transcriptKey, ifMatch: etag)
            } catch let error as HttpSyncError where error.statusCode == 412 {
                throw RecordingBackupError.changed
            }
        }
        try Task.checkCancellation()
        let response = try await publish(metaKey, RecordingBackupCoding.encode(upload.meta))
        if let etag = response.etag, !etag.isEmpty {
            metaCache.store(upload.meta, for: cacheKey, etag: etag)
        } else {
            metaCache.remove(cacheKey)
        }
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
        guard let expected = entry.transcriptHash else { return nil }
        // The user chose the copy in the listing. A second device may have replaced
        // it or removed it while the (much larger) recording was downloading.
        guard let fetched = try await transport.getBounded(key: Self.transcriptKey(entry.id), maxBytes: PodcastTranscript.maximumBytes),
              expected == "unknown" || expected == RecordingBackupCoding.hash(fetched.body) else {
            throw RecordingBackupError.changed
        }
        return fetched.body
    }

    func delete(_ entry: RecordingBackupEntry) async throws {
        let id = entry.id
        guard entry.meta.isUsable else { throw RecordingBackupError.invalid }
        let transport = makeTransport { _ in }
        let description = Self.metaKey(id), text = Self.transcriptKey(id)
        let audio = Self.audioKey(id, entry.meta.fileExtension)
        func snapshot() async throws -> [String: HttpSyncKvKeyMeta] {
            var files: [String: HttpSyncKvKeyMeta] = [:]
            try await transport.listAll(prefix: Self.prefix + id + "/", since: nil) { files[$0.key] = $0 }
            return files
        }
        let files = try await snapshot()
        if files.isEmpty { return }
        guard let descriptionTag = files[description]?.etag, let audioTag = files[audio]?.etag,
              let audioSize = files[audio]?.size,
              let published = try await transport.getBounded(key: description, maxBytes: Self.maximumMetaBytes),
              RecordingBackupCoding.hash(published.body) == descriptionTag,
              let meta = RecordingBackupCoding.decode(published.body) else { throw RecordingBackupError.changed }
        let textTag = files[text]?.etag
        guard files[text] == nil || textTag != nil else { throw RecordingBackupError.changed }
        try entry.checkReviewedCopy(RecordingBackupEntry(meta: meta, audioBytes: Int64(audioSize),
                                                        transcriptHash: textTag, revision: audioTag))
        let originalText = try await transcript(entry, transport)
        try Task.checkCancellation()
        // Unpublish first. Never sweep the prefix: another device may have
        // added a file the user didn't see. Each DELETE also checks its ETag.
        var unpublished = false
        do {
            try await transport.delete(key: description, ifMatch: descriptionTag)
            unpublished = true
            metaCache.remove(cacheScope + "/" + description)
            let remaining = try await snapshot()
            guard remaining[description] == nil, remaining[text] == files[text],
                  remaining[audio]?.etag == audioTag else { throw RecordingBackupError.changed }
            if let textTag { try await transport.delete(key: text, ifMatch: textTag) }
            try await transport.delete(key: audio, ifMatch: audioTag)
        } catch {
            // If the audio is still present, let the user see and retry a
            // partial deletion. Never overwrite a concurrent publication.
            if unpublished, let remaining = try? await snapshot(),
               remaining[description] == nil, remaining[audio]?.etag == audioTag {
                if let originalText, remaining[text] == nil {
                    _ = try? await transport.put(key: text, contentType: Self.json, body: originalText, condition: .absent)
                }
                _ = try? await transport.put(key: description, contentType: Self.json, body: published.body, condition: .absent)
            }
            if (error as? HttpSyncError)?.statusCode == 412 { throw RecordingBackupError.changed }
            throw error
        }
    }

    /// Caches decoded `meta.json` records by ETag so revisiting the Podcasts tab skips repeated GETs.
    private final class MetaCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (etag: String, meta: RecordingBackupMeta)] = [:]
        private static let maxEntries = 512

        func meta(for key: String, etag: String?) -> RecordingBackupMeta? {
            guard let etag, !etag.isEmpty else { return nil }
            return lock.withLock { entries[key]?.etag == etag ? entries[key]?.meta : nil }
        }
        func store(_ meta: RecordingBackupMeta, for key: String, etag: String?) {
            guard let etag, !etag.isEmpty else { return }
            lock.withLock {
                if entries.count >= Self.maxEntries, entries[key] == nil, let oldest = entries.keys.first {
                    entries[oldest] = nil
                }
                entries[key] = (etag, meta)
            }
        }
        func remove(_ key: String) { lock.withLock { entries[key] = nil } }
        func clearAll() { lock.withLock { entries.removeAll() } }
        func prune(scopePrefix: String, keeping active: Set<String>) {
            lock.withLock {
                entries = entries.filter { !$0.key.hasPrefix(scopePrefix) || active.contains($0.key) }
            }
        }
    }
}
