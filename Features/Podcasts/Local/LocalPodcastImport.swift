import AVFoundation
import Foundation
import UniformTypeIdentifiers
import ViewerCore

/// One audio/transcript pair can have different names. In a batch, only pair
/// unique matching filenames, never the order returned by a file provider.
nonisolated struct LocalPodcastImport {
    struct Recording {
        let audio: URL
        let transcript: URL?
    }

    static let transcriptTypes = ["srt", "vtt", "json"].compactMap { UTType(filenameExtension: $0) }
    let recordings: [Recording]
    let unmatched: [URL]

    init(_ files: [URL]) {
        let audio = files.filter { LocalPodcastLibrary.audioExtensions.contains($0.pathExtension.lowercased()) }
        let other = files.filter { !LocalPodcastLibrary.audioExtensions.contains($0.pathExtension.lowercased()) }
        func stem(_ url: URL) -> String {
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            // Book Sync exports <12 hex digits>-original.mp3 and <id>-transcript.json.
            let prefix = name.prefix(12)
            if prefix.count == 12, prefix.allSatisfy(\.isHexDigit),
               name == prefix + "-original" || name == prefix + "-transcript" { return String(prefix) }
            return name
        }
        let audioByName = Dictionary(grouping: audio, by: stem)
        let byName = Dictionary(grouping: other, by: stem)
        var used = Set<URL>()
        recordings = audio.map { url in
            let candidates = audio.count == 1 && other.count == 1 ? other : byName[stem(url)] ?? []
            let match = audioByName[stem(url)]?.count == 1 && candidates.count == 1 ? candidates.first : nil
            if let match { used.insert(match) }
            return Recording(audio: url, transcript: match)
        }
        unmatched = other.filter { !used.contains($0) }
    }
}

nonisolated enum TranscriptImportError: LocalizedError {
    case invalid, tooLarge, tooMuchText, timing, changed
    var errorDescription: String? {
        switch self {
        case .invalid: "Choose a timed SRT, WebVTT, or Book Sync transcript JSON file."
        case .tooLarge: "The transcript must fit within 2 MB, including its saved timing and text."
        case .tooMuchText: "Use at most 10,000 lines and 2,000 characters per line or translation."
        case .timing: "The timestamps don’t fit this recording. Check that you chose the right transcript."
        case .changed: "The recording or transcript changed during import. Please choose it again."
        }
    }
}

/// A local file has no authority over the target ID. Only the explicit Files
/// import rebinds it. Sync, download and backup paths still enforce exact IDs.
nonisolated struct LocalTranscriptImport: Sendable {
    let episode: LocalPodcastEpisode
    let transcript: PodcastTranscript
    let encoded: Data

    @concurrent static func read(_ url: URL, for episode: LocalPodcastEpisode, audio: URL?) async throws -> Self {
        // Older indexes can contain a positive estimate for variable-bit-rate
        // recordings. Validate the final cue against the same clock as playback.
        let duration: Double
        if let audio {
            let asset = AVURLAsset(url: audio, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            duration = try await asset.load(.duration).seconds
        } else {
            duration = episode.durationSeconds
        }
        guard duration.isFinite, duration > 0 else { throw LocalPodcastError.notAudio }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var failure: NSError?
        var bytes: Data?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &failure) { source in
            guard let file = try? FileHandle(forReadingFrom: source) else { return }
            defer { try? file.close() }
            bytes = try? file.read(upToCount: PodcastTranscript.maximumBytes + 1)
        }
        try Task.checkCancellation()
        guard failure == nil, let bytes else { throw LocalPodcastError.unreadable }
        return try Self(data: bytes, filename: url.lastPathComponent, episode: episode, duration: duration)
    }

    init(data: Data, filename: String, episode: LocalPodcastEpisode, duration measured: Double? = nil) throws {
        guard data.count <= PodcastTranscript.maximumBytes else { throw TranscriptImportError.tooLarge }
        let lines: [PodcastTranscriptLine]
        switch (filename as NSString).pathExtension.lowercased() {
        case "srt", "vtt":
            do {
                let track = try SubtitleTrack(data: data, filename: filename)
                lines = track.cues.map {
                    PodcastTranscriptLine(start: $0.start, end: $0.end, text: $0.text, readings: $0.readings)
                }
            } catch SubtitleError.size { throw TranscriptImportError.tooLarge }
            catch { throw TranscriptImportError.invalid }
        case "json":
            guard let source = try? PodcastRules.decoder().decode(PodcastTranscript.self, from: data),
                  source.version == 1 else { throw TranscriptImportError.invalid }
            lines = source.lines
        default: throw TranscriptImportError.invalid
        }
        let duration = measured ?? episode.durationSeconds
        // Apply the server's limits before creating thousands of interactive transcript rows.
        guard lines.count <= 10_000, lines.allSatisfy({
            $0.text.unicodeScalars.count <= 2_000 && ($0.english?.unicodeScalars.count ?? 0) <= 2_000
        }) else { throw TranscriptImportError.tooMuchText }
        var candidate = PodcastTranscript(episode: episode.id, duration: duration, lines: lines)
        guard let valid = candidate.validated(episodeID: episode.id), valid.lines.count == lines.count else {
            throw TranscriptImportError.invalid
        }
        for i in candidate.lines.indices {
            // Encoders often round the final cue up. Never offer a seek past the recording.
            guard candidate.lines[i].start < duration, candidate.lines[i].end <= duration + 1 else {
                throw TranscriptImportError.timing
            }
            candidate.lines[i].end = min(candidate.lines[i].end, duration)
        }
        let encoded = try PodcastRules.encoder().encode(candidate)
        guard encoded.count <= PodcastTranscript.maximumBytes else { throw TranscriptImportError.tooLarge }
        self.episode = episode
        self.transcript = candidate
        self.encoded = encoded
    }
}
