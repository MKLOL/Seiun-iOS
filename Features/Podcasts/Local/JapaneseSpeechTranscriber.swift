import AudioToolbox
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
        case .noSpeech: "No speech was recognized in this recording."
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
    func transcribeVideo(audio: URL, progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws -> SpeechTranscription
}

extension PodcastTranscribing {
    func transcribeVideo(audio: URL, progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws -> SpeechTranscription {
        try await transcribe(audio: audio, progress: progress)
    }
}

/// SpeechAnalyzer's file initializer can fail at EOF on exact-length AAC exports on iOS 26.
/// Read PCM on demand in the recognizer's native format. Core Audio converts the sample
/// rate and channel layout as it decodes, without staging an uncompressed copy on disk.
@available(iOS 26, *)
actor SpeechFileInput {
    private let file: ExtAudioFileRef
    private let format: AVAudioFormat
    private var silence = SpeechSilence()
    private var remainingFrames: Int64?
    private let trackActivity: Bool
    var audibleSeconds: Set<Int> { silence.audibleSeconds }

    init(url: URL, format: AVAudioFormat, trackActivity: Bool = false) throws {
        var opened: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &opened) == noErr, let opened else {
            throw SpeechTranscriptionError.unreadableAudio
        }
        guard ExtAudioFileSetProperty(opened, kExtAudioFileProperty_ClientDataFormat,
                                      UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                                      format.streamDescription) == noErr else {
            ExtAudioFileDispose(opened)
            throw SpeechTranscriptionError.unreadableAudio
        }
        self.file = opened
        self.format = format
        self.trackActivity = trackActivity
    }

    isolated deinit { ExtAudioFileDispose(file) }

    /// Seek in source frames. The buffer limit uses the recognizer's sample rate.
    func select(_ window: Range<Double>, sourceRate: Double) throws {
        let start = (window.lowerBound * sourceRate).rounded()
        let length = ((window.upperBound - window.lowerBound) * format.sampleRate).rounded()
        guard sourceRate.isFinite, sourceRate > 0, start >= 0, length > 0,
              let firstFrame = Int64(exactly: start), let frameCount = Int64(exactly: length),
              ExtAudioFileSeek(file, firstFrame) == noErr
        else { throw SpeechTranscriptionError.unreadableAudio }
        remainingFrames = frameCount
    }

    func next() throws -> AnalyzerInput? {
        try Task.checkCancellation()
        var frames = AVAudioFrameCount(min(8192, remainingFrames ?? 8192))
        guard frames > 0 else { return nil }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw SpeechTranscriptionError.unreadableAudio
        }
        pcm.frameLength = frames
        guard ExtAudioFileRead(file, &frames, pcm.mutableAudioBufferList) == noErr else {
            throw SpeechTranscriptionError.unreadableAudio
        }
        guard frames > 0 else { return nil }
        pcm.frameLength = frames
        if let remainingFrames { self.remainingFrames = remainingFrames - Int64(frames) }
        silence.observe(pcm, trackActivity: trackActivity)
        return AnalyzerInput(buffer: pcm)
    }

    func pauses(through end: Double) -> [Range<Double>] {
        silence.takePauses(through: end)
    }
}

/// Some time stamps include the entire preceding breath in the next character.
/// Keep just the quiet spans in the same PCM stream the model hears.
nonisolated struct SpeechSilence {
    private var frames = 0
    private var lastSound = 0
    private var pauses: ArraySlice<Range<Double>> = []
    private(set) var audibleSeconds = Set<Int>()

    mutating func observe(_ buffer: AVAudioPCMBuffer, trackActivity: Bool = false) {
        let rate = buffer.format.sampleRate
        guard buffer.format.channelCount == 1, rate > 0 else { return }
        // A 10 ms window is quiet only when every sample is below about −50 dBFS.
        let count = Int(buffer.frameLength)
        let window = max(1, Int(rate / 100))
        let shorts = buffer.int16ChannelData?.pointee
        let floats = buffer.floatChannelData?.pointee
        for offset in stride(from: 0, to: count, by: window) {
            let end = min(count, offset + window)
            let audible: Bool
            if let shorts {
                audible = (offset..<end).contains { shorts[$0].magnitude > 104 }
            } else if let floats {
                audible = (offset..<end).contains { abs(floats[$0]) > 0.00316 }
            } else { return }
            guard audible else { continue }
            if trackActivity { audibleSeconds.insert(Int(Double(frames + offset) / rate)) }
            if Double(frames + offset - lastSound) >= rate * 0.35 {
                pauses.append(Double(lastSound) / rate ..< Double(frames + offset) / rate)
            }
            lastSound = frames + end
        }
        frames += count
    }

    mutating func takePauses(through end: Double) -> [Range<Double>] {
        let ready = pauses.prefix { $0.upperBound <= end }
        pauses.removeFirst(ready.count)
        if pauses.isEmpty { pauses = [] }
        return Array(ready)
    }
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
        return try await Self.run(audio: audio, video: false, progress: progress).speech
    }

    @concurrent func transcribeVideo(audio: URL, progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws -> SpeechTranscription {
        guard #available(iOS 26, *) else { throw SpeechTranscriptionError.unsupportedSystem }
        let initial = try await Self.run(audio: audio, video: true) { stage in
            if case .transcribing(let fraction) = stage { progress(.transcribing(0.90 * fraction)) }
            else { progress(stage) }
        }
        return try await VideoSpeechRefinement.refine(initial.speech, audible: initial.audible, progress: progress) { window in
            try await Self.run(audio: audio, video: true, window: window, progress: { _ in }).speech.lines
        }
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
    @concurrent private static func run(audio: URL, video: Bool, window: Range<Double>? = nil,
                                         progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void) async throws
        -> (speech: SpeechTranscription, audible: Set<Int>) {
        // The newer model is preferred; devices that cannot run it use the dictation model.
        if SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: japanese) {
            return try await collect(transcriber(locale), audio: audio, video: video, window: window, progress: progress) { $0.text }
        }
        if let locale = await DictationTranscriber.supportedLocale(equivalentTo: japanese) {
            return try await collect(dictation(locale), audio: audio, video: video, window: window, progress: progress) { $0.text }
        }
        throw SpeechTranscriptionError.languageUnavailable
    }

    @available(iOS 26, *)
    private static func collect<Module: SpeechModule>(
        _ module: Module, audio: URL, video: Bool, window: Range<Double>?,
        progress: @escaping @Sendable (SpeechTranscriptionStage) -> Void,
        text: @escaping @Sendable (Module.Result) -> AttributedString
    ) async throws -> (speech: SpeechTranscription, audible: Set<Int>) {
        try await installModel(for: module, progress: progress)
        // Some simulators report an installed model with no usable audio format.
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw SpeechTranscriptionError.languageUnavailable
        }
        try Task.checkCancellation()
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: audio) } catch { throw SpeechTranscriptionError.unreadableAudio }
        let rate = file.fileFormat.sampleRate
        let duration = rate > 0 ? Double(file.length) / rate : 0
        progress(.transcribing(0))
        let reader = try SpeechFileInput(url: audio, format: format, trackActivity: video && window == nil)
        if let window { try await reader.select(window, sourceRate: rate) }
        let input = AsyncThrowingStream<AnalyzerInput, Error>(unfolding: { try await reader.next() })
        let analyzer = SpeechAnalyzer(inputSequence: input, modules: [module])
        var lines: [PodcastTranscriptLine] = []
        do {
            try await withTaskCancellationHandler {
                async let finish: Void = analyzer.finalizeAndFinishThroughEndOfInput()
                for try await result in module.results {
                    let pieces = tokens(in: text(result), fallback: result.range)
                    let pauses = await reader.pauses(through: result.range.end.seconds)
                    let captions = video ? SpeechLineSegmenter.videoLines(from: pieces, pauses: pauses)
                                         : SpeechLineSegmenter.lines(from: pieces, pauses: pauses)
                    for var line in captions {
                        // Passages arrive in order; keep that true of the lines for the highlighter.
                        line.start = max(line.start, lines.last?.start ?? 0)
                        line.end = max(line.end, line.start)
                        lines.append(line)
                    }
                    let read = result.range.end.seconds
                    if duration > 0, read.isFinite { progress(.transcribing(min(1, max(0, read / duration)))) }
                }
                try await finish
            } onCancel: {
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let error = error as? SpeechTranscriptionError { throw error }
            log.error("Speech analysis failed: \(error.localizedDescription, privacy: .private)")
            throw SpeechTranscriptionError.analysisFailed
        }
        try Task.checkCancellation()
        guard !lines.isEmpty else { throw SpeechTranscriptionError.noSpeech }
        return (SpeechTranscription(lines: lines, duration: max(duration, lines.last?.end ?? 0)), await reader.audibleSeconds)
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
