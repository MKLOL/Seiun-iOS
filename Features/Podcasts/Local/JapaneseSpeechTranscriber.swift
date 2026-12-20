import AVFAudio
import CoreMedia
import Foundation
import OSLog
import Speech

nonisolated enum SpeechTranscriptionStage: Equatable, Sendable {
    /// Apple's Japanese speech model is being fetched; the fraction is unknown until it starts.
    case preparingModel(Double?)
    /// The share of the recording read so far.
    case transcribing(Double)
}

nonisolated enum SpeechTranscriptionError: LocalizedError, Equatable {
    case unsupportedSystem, languageUnavailable, modelDownload, unreadableAudio, analysisFailed, noSpeech
    var errorDescription: String? {
        switch self {
        case .unsupportedSystem: "Transcription needs iOS 26 or later."
        case .languageUnavailable: "Japanese transcription is not available on this device."
        case .modelDownload: "Could not download Apple’s Japanese speech model. Connect to the internet and try again."
        case .unreadableAudio: "This recording could not be decoded for transcription."
        case .analysisFailed: "Transcription could not run on this recording. Try again."
        case .noSpeech: "No speech was recognised in this recording."
        }
    }
}

nonisolated struct SpeechTranscription: Equatable, Sendable {
    var lines: [PodcastTranscriptLine]
    var duration: Double
}

/// Makes timed transcript lines from a recording. Tests supply their own in place of the
/// speech model, which only exists on a device.
nonisolated protocol PodcastTranscribing: Sendable {
    /// Whether transcription can run at all on this system.
    var isSupported: Bool { get }
    /// True when no download is needed before the first transcription.
    func isModelInstalled() async -> Bool
    func transcribe(audio: URL, progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws -> SpeechTranscription
}

/// Apple's on-device Japanese recogniser. The audio is analysed on the device; the only
/// network use is the system fetching the language model from Apple the first time.
///
/// `SFSpeechRecognizer`, the API available before iOS 26, stops after one minute of audio,
/// so there is no fallback for older systems.
nonisolated struct AppleJapaneseTranscriber: PodcastTranscribing {
    private static let japanese = Locale(identifier: "ja-JP")
    private static let log = Logger(subsystem: "com.ristache.seiun", category: "speech")

    var isSupported: Bool {
        if #available(iOS 26, *) { true } else { false }
    }

    func isModelInstalled() async -> Bool {
        guard #available(iOS 26, *) else { return false }
        if SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Self.japanese) {
            return await AssetInventory.status(forModules: [Self.transcriber(locale)]) == .installed
        }
        if let locale = await DictationTranscriber.supportedLocale(equivalentTo: Self.japanese) {
            return await AssetInventory.status(forModules: [Self.dictation(locale)]) == .installed
        }
        return false
    }

    func transcribe(audio: URL, progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws -> SpeechTranscription {
        guard #available(iOS 26, *) else { throw SpeechTranscriptionError.unsupportedSystem }
        return try await Self.run(audio: audio, progress: progress)
    }

    @available(iOS 26, *)
    private static func transcriber(_ locale: Locale) -> SpeechTranscriber {
        // Only finished text is wanted, each character stamped with when it was spoken.
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
    }

    @available(iOS 26, *)
    private static func dictation(_ locale: Locale) -> DictationTranscriber {
        DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                             reportingOptions: [], attributeOptions: [.audioTimeRange])
    }

    /// Decoding and collecting an hour of speech must not occupy the main actor.
    @available(iOS 26, *)
    @concurrent private static func run(audio: URL, progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws -> SpeechTranscription {
        // The newer model is preferred; devices that cannot run it use the dictation model.
        if SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: japanese) {
            return try await collect(transcriber(locale), audio: audio, progress: progress) { $0.text }
        }
        if let locale = await DictationTranscriber.supportedLocale(equivalentTo: japanese) {
            return try await collect(dictation(locale), audio: audio, progress: progress) { $0.text }
        }
        throw SpeechTranscriptionError.languageUnavailable
    }

    @available(iOS 26, *)
    private static func collect<Module: SpeechModule>(
        _ module: Module, audio: URL, progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void,
        text: @escaping @Sendable (Module.Result) -> AttributedString
    ) async throws -> SpeechTranscription {
        try await installModel(for: module, progress: progress)
        // The simulator reports an installed model that accepts no audio at all.
        guard await !module.availableCompatibleAudioFormats.isEmpty else { throw SpeechTranscriptionError.languageUnavailable }
        try Task.checkCancellation()
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: audio) } catch { throw SpeechTranscriptionError.unreadableAudio }
        let rate = file.fileFormat.sampleRate
        let duration = rate > 0 ? Double(file.length) / rate : 0
        progress(.transcribing(0))
        let analyzer: SpeechAnalyzer
        do { analyzer = try await SpeechAnalyzer(inputAudioFile: file, modules: [module], finishAfterFile: true) }
        catch is CancellationError { throw CancellationError() }
        catch {
            // Apple's description names no file, text or person.
            log.error("Speech analysis could not start: \(error.localizedDescription, privacy: .private)")
            throw SpeechTranscriptionError.analysisFailed
        }

        var lines: [PodcastTranscriptLine] = []
        try await withTaskCancellationHandler {
            // The sequence ends by itself once the analyser has read the whole file.
            for try await result in module.results {
                for var line in SpeechLineSegmenter.lines(from: tokens(in: text(result), fallback: result.range)) {
                    // Passages arrive in order; keep that true of the lines for the highlighter.
                    line.start = max(line.start, lines.last?.start ?? 0)
                    line.end = max(line.end, line.start)
                    lines.append(line)
                }
                let read = result.range.end.seconds
                if duration > 0, read.isFinite { progress(.transcribing(min(1, max(0, read / duration)))) }
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
        try Task.checkCancellation()
        guard !lines.isEmpty else { throw SpeechTranscriptionError.noSpeech }
        return SpeechTranscription(lines: lines, duration: max(duration, lines.last?.end ?? 0))
    }

    @available(iOS 26, *)
    private static func installModel(for module: any SpeechModule, progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws {
        switch await AssetInventory.status(forModules: [module]) {
        case .installed: return
        case .unsupported: throw SpeechTranscriptionError.languageUnavailable
        default: break
        }
        do {
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
            progress(.preparingModel(nil))
            let observation = request.progress.observe(\.fractionCompleted) { value, _ in
                let fraction = value.fractionCompleted
                progress(.preparingModel(fraction.isFinite ? min(1, max(0, fraction)) : nil))
            }
            defer { observation.invalidate() }
            let downloadProgress = request.progress
            try await withTaskCancellationHandler {
                try await request.downloadAndInstall()
            } onCancel: {
                downloadProgress.cancel()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw SpeechTranscriptionError.modelDownload
        }
    }

    /// Reads the per-character time stamps the recogniser attaches to its text.
    @available(iOS 26, *)
    static func tokens(in text: AttributedString, fallback: CMTimeRange) -> [TimedSpeechToken] {
        var tokens: [TimedSpeechToken] = []
        for run in text.runs {
            let piece = String(text[run.range].characters)
            guard !piece.isEmpty else { continue }
            if let range = run.audioTimeRange, range.start.seconds.isFinite, range.end.seconds.isFinite {
                tokens.append(TimedSpeechToken(text: piece, start: max(0, range.start.seconds), end: max(0, range.end.seconds)))
            } else if let last = tokens.indices.last {
                // Text without its own time was said with what precedes it.
                tokens[last].text += piece
            } else {
                let start = fallback.start.seconds.isFinite ? max(0, fallback.start.seconds) : 0
                tokens.append(TimedSpeechToken(text: piece, start: start, end: start))
            }
        }
        return tokens
    }
}
