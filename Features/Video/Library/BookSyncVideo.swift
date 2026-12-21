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

    var key: String { Self.index + id + "/entry.json" }
    static func directory(_ id: String) -> String { "videos/v1/files/\(id)/" }
    var sourceKey: String { Self.directory(id) + japanese + "/source.ja.srt" }
    var translationKey: String { Self.directory(id) + translated + "/translation.translated.srt" }
    func partKey(_ number: Int) -> String { Self.directory(id) + digest + "/\(number).part" }

    var isValid: Bool {
        PodcastRules.validID(id) && PodcastRules.validID(japanese) && PodcastRules.validID(translated)
            && !title.isEmpty && title.utf8.count <= 1024 && !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !container.isEmpty && container.utf8.count <= 12 && container.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
            && VideoOpenedFile.isVideo(URL(fileURLWithPath: "video." + container))
            && bytes > 0 && PodcastRules.validID(digest)
    }
}

nonisolated enum VideoTransferError: LocalizedError {
    case missingText, invalid, existing, insufficientSpace, changed
    var errorDescription: String? {
        switch self {
        case .missingText: "Add Japanese subtitles and a translated SRT before uploading. Book Sync keeps all three files together."
        case .invalid: "The video or subtitles are incomplete or damaged. Try uploading all three files again from the original device."
        case .existing: "This video is already on this device."
        case .insufficientSpace: "Free up space for the video and try again."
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

    func list() async throws -> [BookSyncVideo] {
        var keys: [String] = []
        try await transport.listAll(prefix: BookSyncVideo.index, since: nil) { meta in
            let leaf = "/entry.json"
            if meta.key.hasPrefix(BookSyncVideo.index), meta.key.hasSuffix(leaf), (meta.size ?? 0) <= BookSyncVideo.indexLimit,
               PodcastRules.validID(String(meta.key.dropFirst(BookSyncVideo.index.count).dropLast(leaf.count))) {
                keys.append(meta.key)
            }
        }
        var result: [BookSyncVideo] = []
        for key in Set(keys) {
            try Task.checkCancellation()
            guard let data = try await transport.getBounded(key: key, maxBytes: BookSyncVideo.indexLimit),
                  let item = try? JSONDecoder().decode(BookSyncVideo.self, from: data.body),
                  item.isValid, item.key == key else { continue }
            result.append(item)
        }
        return result.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    @concurrent func upload(_ input: VideoTransferSource, progress: @escaping Progress) async throws -> BookSyncVideo {
        let movie = input.movie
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
                                 bytes: size, digest: digest, japanese: ContentHash.data(japanese), translated: ContentHash.data(translated))
        guard item.isValid else { throw VideoTransferError.invalid }
        var uploaded = [String: String]()
        try await transport.listAll(prefix: BookSyncVideo.directory(movie.id) + digest + "/", since: nil) { meta in
            uploaded[meta.key] = meta.etag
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
            if uploaded[key] != "sha256:" + hash {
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
            let response = try await transport.put(key: key, contentType: "application/x-subrip", body: data)
            guard response.key == key, response.size == data.count, response.etag == "sha256:" + hash else { throw VideoTransferError.invalid }
        }
        try Task.checkCancellation()
        _ = try await transport.put(key: item.key, contentType: "application/json", body: JSONEncoder().encode(item))
        progress(1)
        return item
    }

    @concurrent func download(_ item: BookSyncVideo, to staging: URL, progress: @escaping Progress) async throws -> DownloadedVideo {
        guard item.isValid else { throw VideoTransferError.invalid }
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let available = try staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let available, available - Int64(BookSyncVideo.partBytes) < Int64(item.bytes) { throw VideoTransferError.insufficientSpace }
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
        let output = staging.appendingPathComponent("episode." + item.container)
        guard fm.createFile(atPath: output.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        var received = 0
        var verified = SHA256()
        for index in 0..<item.partCount {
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
        guard received == item.bytes, Self.hex(verified.finalize()) == item.digest, try ContentHash.movie(at: output) == item.id else { throw VideoTransferError.invalid }
        return DownloadedVideo(entry: item, video: output, source: japanese, translation: translated, track: track)
    }
}
