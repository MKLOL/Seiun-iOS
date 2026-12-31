// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import Foundation
import ViewerCore
import VLCKit

/// A video shares the podcast speech queue and recognizer. No audio, transcript or movie
/// is sent to a service. Only the final timed Japanese track is kept.
@MainActor struct VideoSpeechJob {
    let movie: LocalMovie
    let store: VideoLibraryStore
    static func key(_ movieID: String) -> String { "video:" + movieID }

    func run(using transcriber: any PodcastTranscribing,
             progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws -> SpeechTranscription {
        try Task.checkCancellation()
        guard let current = store.movies.first(where: { $0.id == movie.id }),
              current.addedAt == movie.addedAt, current.subtitleFile == nil else { throw CancellationError() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(StorageCleanup.speechSessionPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let selection = Int(store.state(for: current).audioTrack.value)
        let audio = try await VideoSpeechAudio.prepare(current, root: store.root, folder: folder, selection: selection)
        try Task.checkCancellation()
        let speech = try await transcriber.transcribeVideo(audio: audio, progress: progress)
        let subtitles = folder.appendingPathComponent("Japanese.srt")
        try await Self.write(speech, to: subtitles)
        try Task.checkCancellation()
        try await store.attachSubtitle(subtitles, to: movie.id, ifStillMissingFor: movie)
        return speech
    }

    @concurrent private static func write(_ speech: SpeechTranscription, to url: URL) async throws {
        let cues = speech.lines.compactMap { line -> SubtitleCue? in
            guard line.start.isFinite, line.end.isFinite, line.start >= 0,
                  line.start < 36_000_000, line.end < 36_000_000 else { return nil }
            return SubtitleCue(start: line.start, end: max(line.start + 0.1, line.end), text: line.text)
        }
        let text = PretranslatedSRT.render(cues: cues)
        guard !text.isEmpty else { throw SpeechTranscriptionError.noSpeech }
        try Task.checkCancellation()
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Capture the index in VLC's track list, including its original codec.
nonisolated struct VideoSentenceTrack: Sendable, Equatable {
    let index: Int
    let count: Int
    let codec: UInt32

    init?(tracks: [VLCMedia.Track], index: Int?) {
        guard let index, tracks.indices.contains(index) else { return nil }
        self.index = index
        count = tracks.count
        codec = tracks[index].codec
    }

    @MainActor init?(player: VLCMediaPlayer) {
        let tracks = player.audioTracks
        self.init(tracks: tracks, index: tracks.firstIndex { $0.isSelected })
    }

    var lookaheadBlocks: UInt32 {
        withUnsafeBytes(of: codec) { bytes in
            if bytes.elementsEqual("flac".utf8) { return 1 }
            // The AVI demuxer uses "mp3 " where Matroska reports "mpga".
            if bytes.elementsEqual("mpga".utf8) || bytes.elementsEqual("mp3 ".utf8) { return 2 }
            return 0
        }
    }
}

#if SEIUN_MAC_BUILD
// Saved words retain the original language and codec across playback sessions.
extension VideoSentenceTrack: Codable {}
#endif

/// A single timed line for a card. Reject invalid times and bound even an
/// accidentally chapter-long subtitle before it reaches either decoder.
nonisolated struct SentenceAudioClip: Sendable {
    let range: CMTimeRange
    let lead: Double
    let tail: Double

    /// A native track can be shorter than its movie. Only the optional
    /// margins may be clipped, never the line itself or its final syllable.
    func containsLine(in segment: CMTimeRange) -> Bool {
        segment.isValid && !segment.isEmpty
            && segment.start.seconds <= range.start.seconds + lead + 0.001
            && segment.end.seconds >= range.end.seconds - tail - 0.001
    }

    /// Video lines need a short lead-in and tail to keep syllables at cue boundaries.
    /// A mistimed subtitle must never silently become the first minute of a chapter.
    init?(videoCue cue: SubtitleCue, delay: Double, duration: Double?) {
        guard cue.start.isFinite, cue.end.isFinite, cue.end > cue.start, delay.isFinite else { return nil }
        let cueStart = cue.start + delay, cueEnd = cue.end + delay
        let start = max(0, cueStart - 0.5)
        let end = min(cueEnd + 0.5, duration ?? .infinity)
        guard min(cueEnd, end) > max(cueStart, start), end - start <= 60 + 1e-7,
              start < 36_000_000 else { return nil }
        lead = min(0.5, max(0, cueStart - start))
        tail = min(0.5, max(0, end - cueEnd))
        range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                            duration: CMTime(seconds: end - start, preferredTimescale: 48_000))
        guard !range.isEmpty else { return nil }
    }

    init?(start: Double, end: Double, duration: Double? = nil) {
        lead = 0
        tail = 0
        guard start.isFinite, end.isFinite, start < 36_000_000 else { return nil }
        let start = max(0, start)
        let end = min(end, duration ?? end)
        guard end > start else { return nil }
        range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                            duration: CMTime(seconds: min(30, end - start), preferredTimescale: 48_000))
        guard !range.isEmpty else { return nil }
    }

    @concurrent func record(movie: LocalMovie, root: URL, track: VideoSentenceTrack) async -> Data? {
        await recording { folder in
            try await VideoSpeechAudio.prepare(movie, root: root, folder: folder, selection: track.index,
                                               clip: self, track: track)
        }
    }

    @concurrent func record(recording url: URL) async -> Data? {
        guard url.isFileURL else { return nil }
        return await recording { folder in
            try await VideoSpeechAudio.extract(url, folder: folder, selection: nil, clip: self)
        }
    }

    private func recording(_ extract: (URL) async throws -> URL) async -> Data? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(StorageCleanup.speechSessionPrefix + UUID().uuidString, isDirectory: true)
        do {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = try await extract(folder)
            try Task.checkCancellation()
            return try Data(contentsOf: url)
        } catch { return nil }
    }
}

nonisolated enum VideoSpeechAudio {
    /// Check audible frames after AAC priming. A final subtitle's padding may
    /// extend past the selected track, so use its actual timeline intersection.
    private static func validate(_ url: URL, expected: Double?) throws {
        let audio = try AVAudioFile(forReading: url)
        let length = Double(audio.length) / audio.fileFormat.sampleRate
        guard length.isFinite, length > 0, expected.map({ abs(length - $0) <= 0.030 }) ?? true else {
            throw SpeechTranscriptionError.unreadableAudio
        }
    }

    /// Keep a linked file's grant only for extraction. Recheck its bounded fingerprint so a
    /// replacement file on a drive cannot silently supply a different recording.
    @concurrent static func prepare(_ movie: LocalMovie, root: URL, folder: URL, selection: Int?,
                                    clip: SentenceAudioClip? = nil, track: VideoSentenceTrack? = nil) async throws -> URL {
        let source: URL
        if let name = movie.localVideoFile {
            source = root.appendingPathComponent("Media").appendingPathComponent(name)
        } else {
            source = try MediaImporter.resolveBookmark(movie.bookmark).url
        }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard source.isFileURL, try ContentHash.movie(at: source) == movie.id else {
            throw SpeechTranscriptionError.unreadableAudio
        }
        let audio = try await extract(source, folder: folder, selection: selection, clip: clip, track: track)
        // Losing a drive can truncate the recording without reporting an export error.
        guard (try? ContentHash.movie(at: source)) == movie.id else { throw SpeechTranscriptionError.unreadableAudio }
        return audio
    }

    /// Export only the audio track. AVFoundation handles native containers and preserves
    /// track timing. VLC can demux the reader's MKV and WebM files on the same device.
    @concurrent static func extract(_ source: URL, folder: URL, selection: Int?, clip: SentenceAudioClip? = nil,
                                    track: VideoSentenceTrack? = nil, polling: Duration = .milliseconds(150)) async throws -> URL {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: source, options: clip == nil ? nil : [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let output = folder.appendingPathComponent("Speech.m4a")
        // If an earlier codec is absent from AVFoundation's list, a valid
        // index can still identify the wrong language. Keep VLC's ordering.
        if let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty,
           track == nil || tracks.count == track?.count {
            var selected = tracks[0]
            if let selection, tracks.indices.contains(selection) {
                selected = tracks[selection]
            } else {
                for track in tracks {
                    if let language = try? await track.load(.languageCode), ["ja", "jpn"].contains(language) {
                        selected = track
                        break
                    }
                }
            }
            do {
                // If AVFoundation omits a codec in a multi-track file, let
                // VLC select that track rather than attaching the wrong one.
                if clip != nil, let selection, !tracks.indices.contains(selection) {
                    throw SpeechTranscriptionError.unreadableAudio
                }
                let composition = AVMutableComposition()
                let range = try await selected.load(.timeRange)
                guard let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw SpeechTranscriptionError.unreadableAudio }
                let segment = clip.map { CMTimeRangeGetIntersection($0.range, otherRange: range) } ?? range
                guard segment.isValid, !segment.isEmpty else { throw SpeechTranscriptionError.unreadableAudio }
                if track != nil, let clip, !clip.containsLine(in: segment) {
                    throw SpeechTranscriptionError.unreadableAudio
                }
                let offset = clip.map { CMTimeSubtract(segment.start, $0.range.start) } ?? CMTimeMaximum(.zero, range.start)
                try audio.insertTimeRange(segment, of: selected, at: offset)
                guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A)
                else { throw SpeechTranscriptionError.unreadableAudio }
                try await exporter.export(to: output, as: .m4a)
                try validate(output, expected: clip.map { CMTimeSubtract(segment.end, $0.range.start).seconds })
                return output
            } catch {
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        if let clip {
            let m4a = folder.appendingPathComponent("Sentence.m4a")
            try await VideoSentenceDecoder.extract(source, clip: clip, selection: selection,
                                                   lookaheadBlocks: track?.lookaheadBlocks ?? 0, to: m4a)
            try validate(m4a, expected: clip.range.duration.seconds)
            return m4a
        }
        let wav = folder.appendingPathComponent("Speech.wav")
        try await exportWithVLC(source, output: wav, selection: selection, polling: polling)
        guard let file = try? AVAudioFile(forReading: wav), file.length > 0 else {
            throw SpeechTranscriptionError.unreadableAudio
        }
        return wav
    }

    @MainActor private static let audioLibrary = VLCLibrary(options: ["--quiet", "--aout=adummy,none", "--no-video"])

    @MainActor private static func exportWithVLC(_ source: URL, output: URL, selection: Int?,
                                                 polling: Duration) async throws {
        guard let media = VLCMedia(url: source), !output.path.contains("'") else {
            throw SpeechTranscriptionError.unreadableAudio
        }
        // Only a private, app-generated output path enters the option. The source is a URL.
        media.addOption(":sout=#transcode{acodec=s16l,channels=1,samplerate=16000}:std{access=file,mux=wav,dst='\(output.path)'}")
        for option in [":no-sout-video", ":no-sout-spu", ":no-sout-all", ":no-sout-display",
                       ":no-sout-keep", ":no-sub-autodetect-file"] { media.addOption(option) }
        if let selection, selection >= 0 { media.addOption(":audio-track=\(selection)") }
        else { media.addOption(":audio-language=ja,jpn,any") }
        let player = VLCMediaPlayer(library: audioLibrary)
        player.media = media
        player.play()
        var lastTime = Int32(-1), opened = false
        let began = ContinuousClock.now
        var changed = began
        do {
            while true {
                try await Task.sleep(for: polling)
                // VLC still reports stopped for a moment after play. Only a file that was opened has
                // a length, so a stop before that is the end only if nothing follows.
                let state = player.state
                if state != .stopped || media.length.intValue > 0 { opened = true }
                if state == .stopped, opened || began.duration(to: .now) > .seconds(2) { break }
                if state == .error { throw SpeechTranscriptionError.unreadableAudio }
                let time = player.time.intValue
                if time != lastTime { changed = .now; lastTime = time }
                if changed.duration(to: .now) > .seconds(45) { throw SpeechTranscriptionError.unreadableAudio }
            }
        } catch {
            player.stop()
            // Retain the player through its asynchronous teardown before removing the WAV.
            await Task { @MainActor in
                for _ in 0..<100 where player.state != .stopped && player.state != .nothingSpecial {
                    try? await Task.sleep(for: .milliseconds(30))
                }
            }.value
            throw error
        }
        player.media = nil
    }
}
