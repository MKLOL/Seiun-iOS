import Foundation
import Observation

/// Runs transcriptions for the reader's recordings one at a time and reports how far each is.
///
/// The speech model works only while the app is running. A transcription interrupted by the
/// system closing the app leaves no partial file; the recording shows "Transcribe" again.
@Observable @MainActor final class LocalPodcastTranscriptions {
    static let shared = LocalPodcastTranscriptions()

    enum State: Equatable {
        case waiting
        case extractingAudio
        case preparingModel(Double?)
        case transcribing(Double)
        case failed(String)
    }

    private(set) var states: [String: State] = [:]
    private let library: LocalPodcastLibrary
    private let transcriber: any PodcastTranscribing
    private var queue: [String] = []
    private var originalTranscriptHashes: [String: String] = [:]
    private var videoJobs: [String: VideoSpeechJob] = [:]
    private var running: (id: String, runID: UUID, task: Task<Void, Never>)?
    /// Lets a waiting caller, such as a test, observe the queue emptying.
    private(set) var completed = 0

    init(library: LocalPodcastLibrary? = nil, transcriber: any PodcastTranscribing = AppleJapaneseTranscriber()) {
        self.library = library ?? .shared
        self.transcriber = transcriber
    }

    var isSupported: Bool { transcriber.isSupported }
    var isIdle: Bool { running == nil && queue.isEmpty }

    func isBusy(_ id: String) -> Bool {
        switch states[id] {
        case .waiting, .extractingAudio, .preparingModel, .transcribing: true
        case .failed, nil: false
        }
    }

    /// Queues a recording. Asking again while it waits or runs changes nothing.
    func start(_ id: String) {
        guard isSupported, !isBusy(id), library.episodes.contains(where: { $0.id == id }) else { return }
        // Retain the readable transcript throughout a retry. A backup restored while
        // queued or running takes precedence over this earlier request.
        originalTranscriptHashes[id] = library.transcriptHash(id)
        states[id] = .waiting
        queue.append(id)
        advance()
    }

    /// An installed model is not consent to analyse a new recording.
    func startConfirmedRecordings(_ ids: [String]) {
        for id in ids where !library.hasTranscript(id) { start(id) }
    }

    func startVideo(_ movie: LocalMovie, store: VideoLibraryStore) {
        guard isSupported, let current = store.movies.first(where: { $0.id == movie.id }),
              current.addedAt == movie.addedAt, current.subtitleFile == nil else { return }
        let id = VideoSpeechJob.key(movie.id)
        guard !isBusy(id) else { return }
        videoJobs[id] = VideoSpeechJob(movie: current, store: store)
        states[id] = .waiting
        queue.append(id)
        advance()
    }

    func cancelVideo(_ movieID: String) {
        let id = VideoSpeechJob.key(movieID)
        guard states[id] != nil else { return }
        videoJobs[id] = nil
        cancel(id)
    }

    func cancel(_ id: String) {
        queue.removeAll { $0 == id }
        originalTranscriptHashes[id] = nil
        states[id] = nil
        if running?.id == id { running?.task.cancel() }
    }

    private func advance() {
        guard running == nil, !queue.isEmpty else {
            ScreenAwake.set(.transcription, running != nil)
            return
        }
        let id = queue.removeFirst()
        let originalHash = originalTranscriptHashes.removeValue(forKey: id)
        let video = videoJobs.removeValue(forKey: id)
        let audio = video == nil ? library.audioURL(id) : nil
        guard video != nil || audio != nil, states[id] != nil else { states[id] = nil; advance(); return }
        if video != nil { states[id] = .extractingAudio }
        // A long recording takes minutes; a locked screen would suspend it.
        ScreenAwake.set(.transcription, true)
        let runID = UUID()
        let transcriber = transcriber
        let task = Task { [weak self] in
            let outcome: Result<SpeechTranscription, Error>
            do {
                let progress: @Sendable (SpeechTranscriptionStage) -> Void = { [weak self] stage in
                    Task { @MainActor in self?.report(stage, for: id, runID: runID) }
                }
                if let video {
                    outcome = .success(try await video.run(using: transcriber, progress: progress))
                } else if let audio {
                    let speech = try await transcriber.transcribe(audio: audio, progress: progress)
                    outcome = .success(await BundledMedia.samples.applyingNarratorReadings(to: speech, source: audio))
                } else { throw CancellationError() }
            } catch { outcome = .failure(error) }
            self?.finish(id, runID: runID, outcome, video: video != nil, originalHash: originalHash)
        }
        running = (id, runID, task)
    }

    /// Progress hops to the main actor and can land after the work ended or was cancelled.
    private func report(_ stage: SpeechTranscriptionStage, for id: String, runID: UUID) {
        guard let current = running, current.id == id, current.runID == runID,
              !current.task.isCancelled, !queue.contains(id), states[id] != nil else { return }
        switch stage {
        case .preparingModel(let fraction): states[id] = .preparingModel(fraction)
        case .transcribing(let fraction): states[id] = .transcribing(fraction)
        }
    }

    private func finish(_ id: String, runID: UUID, _ outcome: Result<SpeechTranscription, Error>, video: Bool, originalHash: String?) {
        guard running?.id == id, running?.runID == runID else { return }
        let reQueued = queue.contains(id)
        let cancelled = reQueued || states[id] == nil || running?.task.isCancelled == true
        running = nil
        switch outcome {
        case .success(let result) where !cancelled:
            do {
                if !video, library.transcriptHash(id) == originalHash {
                    try library.saveTranscript(PodcastTranscript(episode: id, duration: result.duration, lines: result.lines), id: id)
                }
                states[id] = nil
            } catch { states[id] = .failed(Self.message(error)) }
        case .failure(let error) where !cancelled && !(error is CancellationError):
            states[id] = .failed(Self.message(error))
        default:
            // If the reader cancelled and immediately started this recording again before the
            // prior task exited, keep its new .waiting state intact for advance().
            if !reQueued { states[id] = nil }
        }
        completed += 1
        advance()
    }

    private static func message(_ error: Error) -> String {
        if let error = error as? SpeechTranscriptionError, let text = error.errorDescription { return text }
        if let error = error as? LocalPodcastError, let text = error.errorDescription { return text }
        return "Transcription failed. Try again."
    }
}
