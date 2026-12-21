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
        let speech = try await transcriber.transcribe(audio: audio, progress: progress)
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

nonisolated enum VideoSpeechAudio {
    /// Keep a linked file's grant only for extraction. Recheck its bounded fingerprint so a
    /// replacement file on a drive cannot silently supply a different recording.
    @concurrent static func prepare(_ movie: LocalMovie, root: URL, folder: URL, selection: Int?) async throws -> URL {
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
        let audio = try await extract(source, folder: folder, selection: selection)
        // Losing the file partway, as with a drive, only ends the recording early. Subtitles for
        // part of a movie must not be saved as if they were complete.
        guard (try? ContentHash.movie(at: source)) == movie.id else { throw SpeechTranscriptionError.unreadableAudio }
        return audio
    }

    /// Export only the audio track. AVFoundation handles native containers and preserves
    /// track timing. VLC can demux the reader's MKV and WebM files on the same device.
    @concurrent static func extract(_ source: URL, folder: URL, selection: Int?, polling: Duration = .milliseconds(150)) async throws -> URL {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: source)
        let output = folder.appendingPathComponent("Speech.m4a")
        if let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty {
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
                let composition = AVMutableComposition()
                let range = try await selected.load(.timeRange)
                guard let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw SpeechTranscriptionError.unreadableAudio }
                try audio.insertTimeRange(range, of: selected, at: CMTimeMaximum(.zero, range.start))
                guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A)
                else { throw SpeechTranscriptionError.unreadableAudio }
                try await exporter.export(to: output, as: .m4a)
                if try AVAudioFile(forReading: output).length > 0 { return output }
            } catch {
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        let wav = folder.appendingPathComponent("Speech.wav")
        try await exportWithVLC(source, output: wav, selection: selection, polling: polling)
        guard let file = try? AVAudioFile(forReading: wav), file.length > 0 else {
            throw SpeechTranscriptionError.unreadableAudio
        }
        return wav
    }

    @MainActor private static let audioLibrary = VLCLibrary(options: ["--quiet", "--aout=adummy,none", "--no-video"])

    @MainActor private static func exportWithVLC(_ source: URL, output: URL, selection: Int?, polling: Duration) async throws {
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
