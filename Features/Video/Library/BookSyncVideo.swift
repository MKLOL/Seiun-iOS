// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import ViewerCore

/// Only the small catalogue entry is mutable. Each referenced part has a content
/// address, so an interrupted upload cannot invalidate an older complete copy.
nonisolated struct BookSyncVideo: Identifiable, Codable, Sendable, Equatable {
    static let index = "videos/v1/index/"
    static let partBytes = 32 * 1024 * 1024
    static let indexLimit = 16 * 1024
    static let catalogueKey = index + "catalogue.json"
    static let catalogueLimit = 2 * 1024 * 1024

    static func indexID(_ key: String) -> String? {
        let leaf = "/entry.json"
        guard key.hasPrefix(index), key.hasSuffix(leaf) else { return nil }
        let id = String(key.dropFirst(index.count).dropLast(leaf.count))
        return PodcastRules.validID(id) ? id : nil
    }

    static let textLimit = 50_000_000
    let id: String
    let title: String
    let container: String
    let bytes: Int
    /// A single whole-file checksum keeps the catalogue entry constant size even
    /// for very large movies. Names never come from user-supplied paths.
    let digest: String
    var partCount: Int { bytes > 0 ? (bytes - 1) / Self.partBytes + 1 : 0 }
    let japanese: String
    let translated: String
    var show: String?
    var season: Int?
    var episode: Int?

    var key: String { Self.index + id + "/entry.json" }
    static func directory(_ id: String) -> String { "videos/v1/files/\(id)/" }
    var sourceKey: String { Self.directory(id) + japanese + "/source.ja.srt" }
    var translationKey: String { Self.directory(id) + translated + "/translation.translated.srt" }
    func partKey(_ number: Int) -> String { Self.directory(id) + digest + "/\(number).part" }

    /// Simulate the PUTs in publication order. A smaller catalogue entry cannot
    /// free space for a part written earlier. Leave the progress reserve alone.
    func checkStorage(_ storage: HttpSyncKvList.Storage, assets: [String: HttpSyncKvKeyMeta],
                      sourceBytes: Int, translationBytes: Int, entryBytes: Int) throws {
        let invalid = HttpSyncError("Book Sync returned inconsistent storage information. Try again.")
        var unlisted = storage.usedBytes - (storage.entryBytes ?? 0)
        guard assets.count <= storage.usedFiles - (storage.entryBytes == nil ? 0 : 1) else { throw invalid }
        for asset in assets.values {
            guard let size = asset.size, size >= 0, size <= unlisted else { throw invalid }
            unlisted -= size
        }
        var used = storage.usedBytes
        var files = storage.usedFiles
        func reserve(_ size: Int, replacing previous: Int?) throws {
            if let previous {
                used -= previous
            } else {
                guard files < storage.limitFiles else { throw VideoTransferError.cloudStorage }
                files += 1
            }
            guard files <= storage.limitFiles, size <= storage.limitBytes - used else {
                throw VideoTransferError.cloudStorage
            }
            used += size
        }
        for index in 0..<partCount {
            let size = min(Self.partBytes, bytes - index * Self.partBytes)
            try reserve(size, replacing: assets[partKey(index)]?.size)
        }
        try reserve(sourceBytes, replacing: assets[sourceKey]?.size)
        try reserve(translationBytes, replacing: assets[translationKey]?.size)
        try reserve(entryBytes, replacing: storage.entryBytes)
    }

    /// URLSession reports bytes in one part. Use the authoritative entry size, even
    /// when the server doesn't send Content-Length or the final part is shorter.
    func downloadFraction(_ sample: HttpSyncTransferSample) -> Double? {
        guard bytes > 0, !sample.uploading, let leaf = sample.key.split(separator: "/").last,
              let part = Int(leaf.prefix(while: { $0.isNumber })), (0..<partCount).contains(part),
              sample.key == partKey(part) else { return nil }
        let start = part * Self.partBytes
        let count = min(Self.partBytes, bytes - start)
        return Double(start + min(count, max(0, Int(sample.completed)))) / Double(bytes)
    }

    var isValid: Bool {
        PodcastRules.validID(id) && PodcastRules.validID(japanese) && PodcastRules.validID(translated)
            && !title.isEmpty && title.utf8.count <= 1024 && !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !container.isEmpty && container.utf8.count <= 12 && container.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
            && VideoOpenedFile.isVideo(URL(fileURLWithPath: "video." + container))
            && bytes > 0 && PodcastRules.validID(digest)
            && VideoEpisode(show: show, season: season, episode: episode).isValid
    }
}

nonisolated enum VideoTransferError: LocalizedError {
    case missingText, invalid, existing, insufficientSpace, cloudStorage, changed
    var errorDescription: String? {
        switch self {
        case .missingText: "Add Japanese subtitles and a translated SRT before uploading. Book Sync keeps all three files together."
        case .invalid: "The video or subtitles are incomplete or damaged. Try uploading all three files again from the original device."
        case .existing: "This video is already on this device."
        case .insufficientSpace: "Free up space for the video and try again."
        case .cloudStorage: "This video and its subtitles would exceed your Book Sync storage or file limit. Nothing new was uploaded. Remove unused files in the KV store on the Book Sync website and try again."
        case .changed: "The video changed while it was being read. Add it again before uploading."
        }
    }
}

nonisolated struct VideoTransferSource: Sendable {
    let movie: LocalMovie
    let root: URL
    let track: SubtitleTrack
    let lines: [String: String]
}

nonisolated struct DownloadedVideo: Sendable {
    let entry: BookSyncVideo
    let video: URL
    let source: URL
    let translation: URL
    let track: SubtitleTrack
}

/// Book Sync limits any assembled object to 900 MiB. Independent, ordered parts allow
/// larger movies, bounded memory use, and reuse of completed parts when retrying.
nonisolated struct BookSyncVideoStore: Sendable {
    typealias Progress = @Sendable (Double) -> Void
    let transport: any HttpSyncKvTransport
    private let account: String

    init(transport: any HttpSyncKvTransport, account: String = UUID().uuidString) {
        self.transport = transport
        self.account = account
    }

    /// Only cache bounded JSON. Both the library identity and the content hash must
    /// still match this listing. NSCache is thread safe and evicts under pressure.
    private final class MetadataCache: @unchecked Sendable {
        let bodies = NSCache<NSString, NSData>()
        init() { bodies.totalCostLimit = 4 * 1024 * 1024; bodies.countLimit = 2_048 }
    }
    private static let cache = MetadataCache()

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// File providers may return fewer bytes than requested before EOF. FileHandle autoreleases
    /// what it reads, so without a pool of its own a loop over a movie keeps every part in memory.
    private static func readPart(_ reader: FileHandle, count: Int) throws -> Data {
        try autoreleasepool {
            guard var bytes = try reader.read(upToCount: count), !bytes.isEmpty else { throw VideoTransferError.changed }
            while bytes.count < count {
                try Task.checkCancellation()
                guard let more = try reader.read(upToCount: count - bytes.count), !more.isEmpty else {
                    throw VideoTransferError.changed
                }
                bytes.append(more)
            }
            return bytes
        }
    }

    /// A drive file can change in place after the first pass. Pin each segment
    /// before uploading so a changed source can never overwrite published bytes.
    private static func fingerprint(_ reader: FileHandle, size: Int) throws -> (String, [SHA256.Digest]) {
        var hasher = SHA256()
        var parts: [SHA256.Digest] = []
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            let data = try readPart(reader, count: min(remaining, BookSyncVideo.partBytes))
            hasher.update(data: data)
            parts.append(SHA256.hash(data: data))
            remaining -= data.count
        }
        try reader.seek(toOffset: 0)
        return (hex(hasher.finalize()), parts)
    }

    private func cached(_ entry: HttpSyncKvKeyMeta) -> Data? {
        guard let tag = entry.etag, !tag.isEmpty,
              let data = Self.cache.bodies.object(forKey: (account + "/" + entry.key + ":" + tag) as NSString),
              entry.size == nil || data.length == entry.size else { return nil }
        return data as Data
    }

    private func cache(_ data: Data, key: String, tag: String) {
        guard !tag.isEmpty else { return }
        Self.cache.bodies.setObject(data as NSData, forKey: (account + "/" + key + ":" + tag) as NSString, cost: data.count)
    }

    /// This optional snapshot is only a shortcut. A bulk upload may still be in progress,
    /// entries can change independently, and deleted movies can remain in the snapshot.
    private func catalogue(_ meta: HttpSyncKvKeyMeta) async throws -> [String: String] {
        let data: Data
        if let hit = cached(meta) {
            data = hit
        } else {
            guard let fetched = try await transport.getBounded(key: meta.key, maxBytes: BookSyncVideo.catalogueLimit)
            else { return [:] }
            cache(fetched.body, key: meta.key, tag: fetched.etag)
            data = fetched.body
        }
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    private static func checkFailure(_ error: Error) throws {
        try Task.checkCancellation()
        if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
        if let status = (error as? HttpSyncError)?.statusCode, status == 401 || status == 403 { throw error }
    }

    /// A page may list hundreds of episodes and playback records. Pipeline only the
    /// remaining uncached reads through the existing global rate limiter.
    private func metadata(prefix: String, limit: Int, accepts: (String) -> Bool) async throws
        -> (bodies: [String: Data], failed: Set<String>) {
        var entries = [String: HttpSyncKvKeyMeta]()
        var bulk: HttpSyncKvKeyMeta?
        try await transport.listAll(prefix: prefix, since: nil) { meta in
            if prefix == BookSyncVideo.index, meta.key == BookSyncVideo.catalogueKey,
               (meta.size ?? 0) <= BookSyncVideo.catalogueLimit {
                bulk = meta
            } else if (meta.size ?? 0) <= limit, accepts(meta.key) {
                entries[meta.key] = meta
            }
        }
        var result = entries.compactMapValues(cached)
        guard result.count < entries.count else { return (result, []) }
        var rows = [String: String]()
        if let bulk {
            do { rows = try await catalogue(bulk) }
            catch { try Self.checkFailure(error) } // Broken optional snapshot. Read the entries directly.
        }
        var firstFailure: Error?
        var failed = Set<String>()
        typealias Read = (String, Data?, Error?)
        try await withThrowingTaskGroup(of: Read.self) { group in
            var inFlight = 0
            for (key, entry) in entries where result[key] == nil {
                try Task.checkCancellation()
                if !rows.isEmpty, let id = BookSyncVideo.indexID(key), let raw = rows[id],
                   raw.utf8.count == entry.size, let tag = entry.etag {
                    let data = Data(raw.utf8)
                    if tag == "sha256:" + ContentHash.data(data) {
                        cache(data, key: key, tag: tag)
                        result[key] = data
                        continue
                    }
                }
                if inFlight == 4, let (fetched, data, error) = try await group.next() {
                    result[fetched] = data
                    if error != nil { failed.insert(fetched) }
                    firstFailure = firstFailure ?? error
                    inFlight -= 1
                }
                inFlight += 1
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        guard let fetched = try await transport.getBounded(key: key, maxBytes: limit)
                        else { return (key, nil, nil) }
                        cache(fetched.body, key: key, tag: fetched.etag)
                        return (key, fetched.body, nil)
                    } catch {
                        // One unreadable playback record must not discard every show's history.
                        guard prefix == VideoProgress.prefix else { throw error }
                        try Self.checkFailure(error)
                        return (key, nil, error)
                    }
                }
            }
            for try await (key, data, error) in group {
                result[key] = data
                if error != nil { failed.insert(key) }
                firstFailure = firstFailure ?? error
            }
        }
        if result.isEmpty, let firstFailure { throw firstFailure }
        return (result, failed)
    }

    @concurrent func list() async throws -> [BookSyncVideo] {
        let entries = try await metadata(prefix: BookSyncVideo.index, limit: BookSyncVideo.indexLimit) {
            BookSyncVideo.indexID($0) != nil
        }
        let decoder = JSONDecoder()
        return entries.bodies.compactMap { key, data -> BookSyncVideo? in
            guard let item = try? decoder.decode(BookSyncVideo.self, from: data),
                  item.isValid, item.key == key else { return nil }
            return item
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Include remote-only episodes. VideoProgress uses the original playback time,
    /// so a later rewind on another installation also changes the recommendation.
    @concurrent func watched(_ entries: [BookSyncVideo]) async throws
        -> (points: [String: VideoProgress], failed: Set<String>) {
        let ids = Set(entries.map(\.id))
        guard !ids.isEmpty else { return ([:], []) }
        let records = try await metadata(prefix: VideoProgress.prefix, limit: VideoProgress.maximumBytes) {
            VideoProgress.movieID($0).map(ids.contains) == true
        }
        var newest = [String: VideoProgress]()
        let decoder = JSONDecoder()
        for (key, data) in records.bodies {
            guard let id = VideoProgress.movieID(key), let point = try? decoder.decode(VideoProgress.self, from: data),
                  point.valid(), newest[id].map({ $0 < point }) ?? true else { continue }
            newest[id] = point
        }
        return (newest, Set(records.failed.compactMap(VideoProgress.movieID)))
    }

    @concurrent func upload(_ input: VideoTransferSource, episode: VideoEpisode? = nil, progress: @escaping Progress) async throws -> BookSyncVideo {
        let movie = input.movie
        let info = episode ?? VideoEpisode(show: movie.show, season: movie.season, episode: movie.episode)
        guard info.isValid else { throw VideoTransferError.invalid }
        guard let sub = movie.subtitleFile, !input.lines.isEmpty else { throw VideoTransferError.missingText }
        let japanese: Data
        if sub.hasSuffix(".srt") {
            // Keep original annotations, encoding and ruby. Other formats need a canonical SRT.
            japanese = try Data(contentsOf: input.root.appendingPathComponent("Subtitles").appendingPathComponent(sub))
        } else {
            japanese = Data(PretranslatedSRT.japaneseSRT(source: input.track).utf8)
        }
        let source = try SubtitleTrack(data: japanese, filename: "episode.ja.srt")
        // Number the translations by the Japanese file sent with them, not by an ASS or WebVTT original.
        let pairs = zip(source.cues, input.track.cues).compactMap { a, b in input.lines[b.id].map { (a.id, $0) } }
        let lines = Dictionary(uniqueKeysWithValues: pairs)
        let translated = Data(PretranslatedSRT.render(source: source, translations: lines).utf8)
        guard source.cues.count == input.track.cues.count,
              zip(source.cues, input.track.cues).allSatisfy({
                  let a = $0.withoutBlankLines, b = $1.withoutBlankLines
                  return a.text == b.text && a.readings == b.readings &&
                  abs(a.start - b.start) <= 0.00051 && abs(a.end - b.end) <= 0.00051
              }), japanese.count <= BookSyncVideo.textLimit,
              translated.count <= BookSyncVideo.textLimit,
              try PretranslatedSRT.parse(translated, source: source, exported: true).count == lines.count else {
            throw VideoTransferError.invalid
        }
        let url: URL
        if let file = movie.localVideoFile {
            url = input.root.appendingPathComponent("Media").appendingPathComponent(file)
        } else {
            url = try MediaImporter.resolveBookmark(movie.bookmark).url
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let attributes = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let size = attributes.fileSize, size > 0,
              try ContentHash.movie(at: url) == movie.id else { throw VideoTransferError.changed }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        let (digest, hashes) = try Self.fingerprint(reader, size: size)
        let item = BookSyncVideo(id: movie.id, title: movie.title, container: url.pathExtension.lowercased(),
                                 bytes: size, digest: digest, japanese: ContentHash.data(japanese), translated: ContentHash.data(translated),
                                 show: info.show, season: info.season, episode: info.episode)
        guard item.isValid else { throw VideoTransferError.invalid }
        let body = try JSONEncoder().encode(item)
        var uploaded = [String: HttpSyncKvKeyMeta]()
        let storage = try await transport.listAll(prefix: BookSyncVideo.directory(movie.id), since: nil) { meta in
            uploaded[meta.key] = meta
        }
        if let storage {
            try item.checkStorage(storage, assets: uploaded, sourceBytes: japanese.count,
                                  translationBytes: translated.count, entryBytes: body.count)
        }
        var sent = 0
        for index in 0..<item.partCount {
            try Task.checkCancellation()
            let count = min(BookSyncVideo.partBytes, size - sent)
            let part = try Self.readPart(reader, count: count)
            let partHash = SHA256.hash(data: part)
            guard partHash == hashes[index] else { throw VideoTransferError.changed }
            let hash = Self.hex(partHash)
            let key = item.partKey(index)
            if uploaded[key]?.etag != "sha256:" + hash || (uploaded[key]?.size ?? count) != count {
                let response = try await transport.put(key: key, contentType: "application/octet-stream", body: part)
                guard response.key == key, response.size == part.count, response.etag == "sha256:" + hash else { throw VideoTransferError.invalid }
            }
            sent += count
            progress(0.95 * Double(sent) / Double(size))
        }
        let after = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard after.fileSize == size, after.contentModificationDate == attributes.contentModificationDate else {
            throw VideoTransferError.changed
        }
        for (key, data, hash) in [(item.sourceKey, japanese, item.japanese), (item.translationKey, translated, item.translated)] {
            try Task.checkCancellation()
            if uploaded[key]?.etag == "sha256:" + hash, uploaded[key]?.size == data.count { continue }
            let response = try await transport.put(key: key, contentType: "application/x-subrip", body: data)
            guard response.key == key, response.size == data.count, response.etag == "sha256:" + hash else { throw VideoTransferError.invalid }
        }
        try Task.checkCancellation()
        let reply = try await transport.put(key: item.key, contentType: "application/json", body: body)
        guard reply.key == item.key, reply.size == body.count, reply.etag == "sha256:" + ContentHash.data(body)
        else { throw VideoTransferError.invalid }
        progress(1)
        return item
    }

    @concurrent func download(_ item: BookSyncVideo, to staging: URL, progress: @escaping Progress) async throws -> DownloadedVideo {
        guard item.isValid else { throw VideoTransferError.invalid }
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let output = staging.appendingPathComponent("episode." + item.container)
        let prior = (try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let complete = prior == item.bytes ? item.partCount : min(prior, item.bytes) / BookSyncVideo.partBytes
        let remaining = complete == item.partCount ? 0 : item.bytes - complete * BookSyncVideo.partBytes
        let available = try staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let available, available - Int64(min(BookSyncVideo.partBytes, remaining)) < Int64(remaining) {
            throw VideoTransferError.insufficientSpace
        }
        func text(_ key: String, _ hash: String, _ name: String) async throws -> URL {
            try Task.checkCancellation()
            guard let file = try await transport.getBounded(key: key, maxBytes: BookSyncVideo.textLimit),
                  ContentHash.data(file.body) == hash else { throw VideoTransferError.invalid }
            let url = staging.appendingPathComponent(name)
            try file.body.write(to: url, options: .atomic)
            return url
        }
        let japanese = try await text(item.sourceKey, item.japanese, "episode.ja.srt")
        let translated = try await text(item.translationKey, item.translated, "episode.translated.srt")
        let track = try SubtitleTrack(data: Data(contentsOf: japanese), filename: japanese.lastPathComponent)
        _ = try PretranslatedSRT.parse(Data(contentsOf: translated), source: track, exported: true)
        if !fm.fileExists(atPath: output.path), !fm.createFile(atPath: output.path, contents: nil) {
            throw CocoaError(.fileWriteUnknown)
        }
        // A task-specific staging directory survives suspension or relaunch. Rehash
        // complete parts and truncate any torn tail before continuing the transfer.
        let writer = try FileHandle(forUpdating: output)
        defer { try? writer.close() }
        var received = 0
        var verified = SHA256()
        for _ in 0..<complete {
            try Task.checkCancellation()
            let data = try Self.readPart(writer, count: min(BookSyncVideo.partBytes, item.bytes - received))
            verified.update(data: data)
            received += data.count
        }
        try writer.truncate(atOffset: UInt64(received))
        if received != 0 { progress(Double(received) / Double(item.bytes)) }
        for index in complete..<item.partCount {
            try Task.checkCancellation()
            let part = staging.appendingPathComponent("segment")
            defer { try? fm.removeItem(at: part) }
            let key = item.partKey(index)
            guard try await transport.downloadToFile(key: key, targetURL: part) != nil,
                  try part.resourceValues(forKeys: [.fileSizeKey]).fileSize == min(BookSyncVideo.partBytes, item.bytes - received)
            else { throw VideoTransferError.invalid }
            let data = try Data(contentsOf: part, options: .mappedIfSafe)
            verified.update(data: data)
            try writer.write(contentsOf: data)
            received += data.count
            progress(Double(received) / Double(item.bytes))
        }
        try writer.synchronize()
        guard received == item.bytes, Self.hex(verified.finalize()) == item.digest, try ContentHash.movie(at: output) == item.id else {
            try? fm.removeItem(at: output)
            throw VideoTransferError.invalid
        }
        return DownloadedVideo(entry: item, video: output, source: japanese, translation: translated, track: track)
    }
}
