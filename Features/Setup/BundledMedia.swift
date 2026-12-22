// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ViewerCore

/// These files are optional in developer builds. The video needs both study tracks.
nonisolated struct BundledMedia {
    static let title = "Welcome to Seiun"
    static let samples = BundledMedia(directory: Bundle.main.resourceURL)
    let audio: URL?
    let video: [URL]?

    init(directory: URL?) {
        func file(_ name: String) -> URL? {
            guard let url = directory?.appendingPathComponent(name),
                  let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, (info.fileSize ?? 0) > 0 else { return nil }
            return url
        }
        audio = file("Seiun Sample.mp3")
        if let movie = file("Seiun Sample.mp4"),
           let japanese = file("Seiun Sample.ja.srt"),
           let translation = file("Seiun Sample.translated.srt") {
            video = [movie, japanese, translation]
        } else {
            video = nil
        }
    }

    /// The tokenizer can pick にっぽんご or わたくし. Supply the narrator’s readings
    /// only for words the recogniser actually heard in this exact recording.
    @concurrent func applyingNarratorReadings(to speech: SpeechTranscription, source: URL) async -> SpeechTranscription {
        guard let audio, FileManager.default.contentsEqual(atPath: source.path, andPath: audio.path) else { return speech }
        var result = speech
        for i in result.lines.indices where result.lines[i].readings == nil {
            let text = result.lines[i].text
            var readings: [SubtitleReading] = []
            for (word, kana) in [("日本語", "にほんご"), ("私", "わたし")] {
                guard let range = text.range(of: word) else { continue }
                readings.append(SubtitleReading(offset: range.lowerBound.utf16Offset(in: text), surface: word, reading: kana))
            }
            if !readings.isEmpty { result.lines[i].readings = readings.sorted { $0.offset < $1.offset } }
        }
        return result
    }

    /// Use the same atomic three-file install as Book Sync, entirely locally. The installer
    /// moves the staged copies into place, so it must never receive the bundle originals.
    @concurrent static func stageVideo(_ urls: [URL], in directory: URL) async throws -> DownloadedVideo {
        guard urls.count == 3 else { throw VideoTransferError.invalid }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let copies = try urls.map { file in
            let copy = directory.appendingPathComponent(file.lastPathComponent)
            try files.copyItem(at: file, to: copy)
            return copy
        }
        let movie = try Data(contentsOf: copies[0], options: .mappedIfSafe)
        let japanese = try Data(contentsOf: copies[1])
        let translated = try Data(contentsOf: copies[2])
        let track = try SubtitleTrack(data: japanese, filename: copies[1].lastPathComponent)
        let lines = try PretranslatedSRT.parse(translated, source: track)
        guard lines.count == track.cues.count else { throw VideoTransferError.invalid }
        let entry = BookSyncVideo(id: try ContentHash.movie(at: copies[0]), title: title, container: "mp4",
                                  bytes: movie.count, digest: ContentHash.data(movie),
                                  japanese: ContentHash.data(japanese), translated: ContentHash.data(translated))
        return DownloadedVideo(entry: entry, video: copies[0], source: copies[1], translation: copies[2], track: track)
    }
}

/// Each local library owns a receipt independent of its contents. Deleting the intro
/// leaves the receipt intact, while a missing resource or failed import can retry.
@MainActor final class WelcomeInstall {
    private var running = false

    func once(in root: URL, install: () async throws -> Void) async {
        let receipt = root.appendingPathComponent(".seiun-welcome")
        guard !running, !FileManager.default.fileExists(atPath: receipt.path) else { return }
        running = true
        defer { running = false }
        do {
            try await install()
            try Data().write(to: receipt, options: .atomic)
        } catch is CancellationError {
            // The tab closed before installation. Try again when it opens.
        } catch {
            Diagnostics.failure("welcome.install_failed", error)
        }
    }
}
