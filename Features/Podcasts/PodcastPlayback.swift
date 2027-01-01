import AVFoundation
import MediaPlayer
import Observation
import ViewerCore

@Observable @MainActor final class PodcastPlayback {
    static let shared = PodcastPlayback()
    private(set) var episode: PodcastEpisode?
    private(set) var original = false
    private let suppliedStore: (any PodcastMediaLibrary)?
    private var store: any PodcastMediaLibrary { suppliedStore ?? PodcastStore.shared }
    private var lastSavedPosition: Double?
    @ObservationIgnored let study: PodcastStudy
    @ObservationIgnored private(set) var studyItem: PodcastStudyItem?
    @ObservationIgnored private var visibleControls = Set<UUID>()
    @ObservationIgnored private var studyTimingLoad: Task<Void, Never>?
    @ObservationIgnored private var studyTimings: [PodcastStudyTiming] = [] {
        didSet { studyLine = nil; studyCue = nil }
    }
    @ObservationIgnored private var studyLine: Int?
    @ObservationIgnored private var studyCue: SubtitleCue?
    var studyVisible: Bool { !visibleControls.isEmpty }
    var studyEnded: Bool { ended || error != nil }
    var audioIsAdvancing: Bool { !seeking && player?.timeControlStatus == .playing }
    var currentStudyCue: SubtitleCue? {
        guard original, let index = PodcastTranscript.line(at: position, count: studyTimings.count,
                                                          start: { studyTimings[$0].start }) else { return nil }
        if studyLine != index {
            studyLine = index
            studyCue = studyTimings[index].cue(at: index)
        }
        return studyCue
    }

    func setStudyVisible(_ visible: Bool, view: UUID) {
        if visible { visibleControls.insert(view) } else { visibleControls.remove(view) }
        study.sample(self)
    }

    func setStudyTranscript(_ transcript: PodcastTranscript, refresh: Bool = true) {
        guard original, transcript.episode == episode?.id, refresh || studyTimings.isEmpty else { return }
        studyTimingLoad?.cancel()
        studyTimingLoad = nil
        studyTimings = transcript.lines.map(PodcastStudyTiming.init)
    }

    /// Playback started from the library can continue without opening Read Along.
    /// Load the times off the playback path and discard late results after a switch.
    private func loadStudyTimings(_ id: String) {
        guard let url = store.transcriptURL(id), let session = studyItem?.session else { return }
        studyTimingLoad = Task.detached(priority: .utility) { [weak self] in
            guard let timings = PodcastStudyTiming.read(url, episodeID: id) else { return }
            await self?.acceptStudyTimings(timings, for: session)
        }
    }

    private func acceptStudyTimings(_ timings: [PodcastStudyTiming], for session: UUID) {
        guard !Task.isCancelled, studyItem?.session == session, original, store.enabled, account == store.account else { return }
        studyTimingLoad = nil
        studyTimings = timings
        if playing { study.sample(self) }
    }

    func recordStudyEvent(_ event: MediaEpisodeEvent, cue: SubtitleCue? = nil, source: String, value: Double? = nil) {
        study.record(self, event, cue: cue, source: source, value: value)
    }

    static let speeds: [Float] = [0.75, 1, 1.25, 1.5, 2]
    private let speedKey: String?

    /// A player made for another library starts at 1× unless it names where its speed is kept.
    init(store: (any PodcastMediaLibrary)? = nil, speedKey: String? = nil, study: PodcastStudy = .shared) {
        suppliedStore = store
        self.study = study
        self.speedKey = speedKey ?? (store == nil ? "podcastPlaybackSpeed" : nil)
        if let key = self.speedKey, let saved = UserDefaults.standard.object(forKey: key) as? Float, Self.speeds.contains(saved) { speed = saved }
    }
    private let audioOwner = UUID()
    private(set) var playing = false {
        didSet {
            if playing { holdsPausedSeek = false }
            else { LongFormAudioCoordinator.shared.end(owner: audioOwner) }
        }
    }
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var error: String?
    var speed: Float = 1 {
        didSet {
            if playing, !awaitingStart, pendingRestore == nil, player?.rate != 0 { player?.rate = speed }; updateNowPlaying()
            if let speedKey, speed != oldValue { UserDefaults.standard.set(speed, forKey: speedKey) }
            if speed != oldValue { recordStudyEvent(.speed, source: "controls", value: Double(speed)) }
        }
    }
    private var player: AVPlayer?
    private var account: String?
    private var ticker: Any?
    private var observer: NSKeyValueObservation?
    @ObservationIgnored private var audioStatus: NSKeyValueObservation?
    private var finished: NSObjectProtocol?
    private var failed: NSObjectProtocol?
    private(set) var seeking = false
    @ObservationIgnored private var holdsPausedSeek = false
    private var ended = false
    private var nowPlayingSession: MPNowPlayingSession?
    private var interrupted: NSObjectProtocol?
    private var routeChanged: NSObjectProtocol?
    private var resumeAfterInterruption = false
    private var commands: [(MPRemoteCommand, Any)] = []
    // Do not seek a stale bookmark to EOF before the real duration is known.
    @ObservationIgnored private var pendingRestore: Double?
    @ObservationIgnored private var awaitingStart = false
    private var seekGeneration = 0
    private var playbackGeneration = 0

    func isCurrent(_ episode: PodcastEpisode, account: String?, original: Bool) -> Bool {
        self.account == account && self.episode?.id == episode.id && self.original == original
    }
    func play(_ episode: PodcastEpisode) { load(episode, original: false, autoplay: true) }
    /// Opening a transcript prepares its saved original position without starting sound.
    func prepareOriginal(_ episode: PodcastEpisode, transcriptDuration: Double? = nil) {
        guard !isCurrent(episode, account: store.account, original: true) || error != nil else { return }
        load(episode, original: true, autoplay: false, transcriptDuration: transcriptDuration)
    }
    func playOriginal(_ episode: PodcastEpisode, from seconds: Double) {
        prepareOriginal(episode)
        guard isCurrent(episode, account: store.account, original: true), error == nil else { return }
        seek(to: seconds)
        if !playing { toggle() }
    }
    /// Continues the original recording from where the reader last stopped.
    func resumeOriginal(_ episode: PodcastEpisode) {
        prepareOriginal(episode)
        guard isCurrent(episode, account: store.account, original: true), error == nil else { return }
        if !playing { toggle() }
    }
    private func load(_ episode: PodcastEpisode, original: Bool, autoplay: Bool, transcriptDuration: Double? = nil) {
        guard store.enabled, let account = store.account,
              let url = store.audioURL(account: account, id: episode.id, original: original),
              store.hasMedia(episode.id, original: original) else {
            SupportLog.record(.podcastMissing)
            error = store.missingMediaMessage(original: original)
            store.mediaChanged(); return
        }
        let timings = original && isCurrent(episode, account: account, original: true) ? studyTimings : []
        stop()
        SupportLog.record(.podcastOpened)
        self.episode = episode; self.account = account; self.original = original; error = nil
        studyItem = PodcastStudyItem(episode, account: account, original: original, library: store)
        studyTimings = timings
        if original { (store as? LocalPodcastLibrary)?.transcriptPlayback = self }
        // The reader supplies its already decoded transcript immediately after preparation.
        if original, timings.isEmpty, transcriptDuration == nil { loadStudyTimings(episode.id) }
        if autoplay { LongFormAudioCoordinator.shared.begin(owner: audioOwner) { [weak self] in self?.pause(source: "otherMedia") } }
        // Transcript times are measured on the decoded original, which may be variable bit
        // rate; estimated timing would let the highlighted line drift from the sound.
        let item = original
            ? AVPlayerItem(asset: AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]))
            : AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = VideoDefaults.isTestRun // simulators play through the Mac's speakers
        self.player = player
        // Reuse the transcript already decoded by the reader. Opening the controls
        // independently can fall back to the recording metadata until AVPlayer is ready.
        duration = max(0, original ? (transcriptDuration ?? Double(episode.durationSeconds)) : (episode.lessonDurationSeconds ?? 0))
        let saved = store.position(account: account, id: episode.id, original: original)
        // Original recordings can have rounded or stale lengths. Preserve a real
        // bookmark (even in the last second) until AVPlayer measures this file.
        // A completed recording already stores zero in savePosition().
        position = saved.isFinite && saved > 0 ? saved : 0
        if original {
            if position >= duration { duration = 0 } // Don't clamp the seek to an estimate.
        } else if duration > 0, position >= duration - 1 {
            position = 0
        }
        pendingRestore = original && position > 0 ? position : nil
        observer = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player?.currentItem === item else { return }
                if item.status == .failed {
                    self.error = PodcastRules.display(item.error?.localizedDescription) ?? "Playback failed."
                    self.seeking = false; self.awaitingStart = false; self.pendingRestore = nil
                    self.playing = false
                    self.study.finish(self, reason: .playbackError)
                    LongFormAudioCoordinator.deactivateAudioIfInactive()
                }
                if item.duration.seconds.isFinite { self.duration = max(0, item.duration.seconds) }
                // Only correct the initial restore. A tap or scrub made while
                // the file was opening must take precedence over its old bookmark.
                if item.status == .readyToPlay, let saved = self.pendingRestore {
                    let measured = item.duration.seconds
                    self.seek(to: measured.isFinite && measured > 0 && saved >= measured ? 0 : saved, restoring: true)
                }
                self.updateNowPlaying()
            }
        }
        // The ticker supplies normal samples. Status edges also close the interval on a
        // stall, even when no more position callbacks will arrive until audio resumes.
        audioStatus = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.player === player, !self.ended, self.error == nil else { return }
                self.study.sample(self)
            }
        }
        ticker = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, self.player === player, !self.seeking, !self.holdsPausedSeek,
                      !self.ended, time.seconds.isFinite else { return }
                self.position = max(0, time.seconds)
                let previousDuration = self.duration
                if item.duration.seconds.isFinite { self.duration = max(0, item.duration.seconds) }
                self.study.sample(self)
                // The system advances the elapsed time from the rate by itself; republish
                // it with each saved position rather than five times a second.
                if self.savePosition(periodic: true) || self.duration != previousDuration { self.updateNowPlaying() }
            }
        }
        finished = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player?.currentItem === item else { return }
                self.playing = false; self.ended = true
                LongFormAudioCoordinator.deactivateAudioIfInactive()
                // Keep the final sentence and skip controls at the end until the next play.
                let end = item.duration.seconds
                if end.isFinite, end > 0 { self.duration = end }
                if self.duration > 0 { self.position = self.duration }
                self.study.finish(self, reason: .completed)
                self.savePosition(); self.updateNowPlaying()
            }
        }
        failed = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            let message = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor in
                guard let self, self.player?.currentItem === item else { return }
                self.error = PodcastRules.display(message) ?? "Playback failed."
                self.pause()
            }
        }
        interrupted = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self, self.player === player else { return }
                if type == .began {
                    let resume = self.playing
                    self.pause(source: "interruption"); self.resumeAfterInterruption = resume
                } else if type == .ended {
                    let resume = self.resumeAfterInterruption && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                    self.resumeAfterInterruption = false
                    if resume, !LongFormAudioCoordinator.shared.isActive { self.toggle(source: "interruption") }
                }
            }
        }
        routeChanged = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                Task { @MainActor in
                    guard let self, self.player === player else { return }
                    self.pause(source: "routeLoss")
                }
            }
        }
        nowPlayingSession = MPNowPlayingSession(players: [player])
        if autoplay { nowPlayingSession?.becomeActiveIfPossible() }
        installCommands()
        if pendingRestore == nil { seek(to: position, restoring: true) }
        else { seeking = true }
        playing = autoplay
        study.sample(self)
        if autoplay {
            playbackGeneration &+= 1
            let generation = playbackGeneration
            LongFormAudioCoordinator.activateAudio(category: .playback, mode: .spokenAudio) { [weak self] activationError in
                guard let self, self.playing, self.playbackGeneration == generation, self.player === player else { return }
                if let activationError {
                    self.error = PodcastRules.display(activationError.localizedDescription) ?? "Playback failed."
                    self.pause()
                    return
                }
                self.awaitingStart = true
                self.startIfReady()
                self.updateNowPlaying()
            }
        }
        updateNowPlaying()
    }
    func toggle() { toggle(source: "transport") }
    private func toggle(source: String) {
        if playing { pause(source: source) } else {
            if let episode, error != nil || ended { load(episode, original: original, autoplay: true); return }
            guard let player, store.enabled, store.account == account else { return }
            // Moving the slider to the end while paused need not emit an
            // end notification. The next Play press should work immediately.
            if duration > 0, position >= duration { seek(to: 0, restoring: true) }
            LongFormAudioCoordinator.shared.begin(owner: audioOwner) { [weak self] in self?.pause(source: "otherMedia") }
            nowPlayingSession?.becomeActiveIfPossible()
            recordStudyEvent(.playRequest, source: source)
            playing = true; error = nil; updateNowPlaying()
            study.sample(self)
            playbackGeneration &+= 1
            let generation = playbackGeneration
            // Dictionary audio played while paused can leave the shared session mixable; reactivate
            // off-main on the serialized session queue so lock-screen controls work without main-thread stalls.
            LongFormAudioCoordinator.activateAudio(category: .playback, mode: .spokenAudio) { [weak self] activationError in
                guard let self, self.playing, self.playbackGeneration == generation, self.player === player else { return }
                if let activationError {
                    self.error = PodcastRules.display(activationError.localizedDescription) ?? "Playback failed."
                    self.pause()
                    return
                }
                self.awaitingStart = true
                self.startIfReady()
                self.updateNowPlaying()
            }
        }
    }
    private func startIfReady() {
        guard awaitingStart, playing, error == nil, !seeking, let player else { return }
        awaitingStart = false
        player.playImmediately(atRate: speed)
    }

    func pause() { pause(source: "transport") }
    func pauseForTranscript() { pause(source: "transcript") }
    private func pause(source: String) {
        playbackGeneration &+= 1
        if playing && error == nil {
            SupportLog.record(.podcastPaused)
            recordStudyEvent(.pauseRequest, source: source)
        }
        awaitingStart = false
        resumeAfterInterruption = false; player?.pause(); playing = false
        if error != nil { study.finish(self, reason: .playbackError) }
        else { study.sample(self) }
        LongFormAudioCoordinator.deactivateAudioIfInactive()
        savePosition(); updateNowPlaying()
    }
    func seek(to seconds: Double) {
        seek(to: seconds, restoring: false)
    }
    private func seek(to seconds: Double, restoring: Bool) {
        guard seconds.isFinite, let player else { return }
        if !restoring { SupportLog.record(.podcastSeeked) }
        let target = max(0, duration > 0 ? min(duration, seconds) : seconds)
        // 600 ticks per second rounded millisecond timestamps into the previous
        // line, leaving its highlight and saved position behind on a paused seek.
        let time = CMTime(seconds: target, preferredTimescale: 1_000_000_000)
        guard time.isNumeric else { return }
        pendingRestore = nil
        if !restoring { recordStudyEvent(.seek, source: target < position ? "backward" : "forward", value: target) }
        seekGeneration += 1; let generation = seekGeneration
        position = target; seeking = true; holdsPausedSeek = false; ended = false
        if !restoring { study.sample(self) }
        savePosition()
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] landed in
            Task { @MainActor in
                guard let self, self.player === player, self.seekGeneration == generation else { return }
                self.seeking = false
                self.startIfReady()
                guard landed else { return }
                let actual = player.currentTime().seconds
                // A sample boundary such as 16,000/48,000 s cannot be expressed
                // in whole nanoseconds. Keep the exact paused cue through late
                // periodic callbacks, but honor larger corrections by the player.
                self.holdsPausedSeek = !self.playing
                if actual.isFinite, self.playing || abs(actual - target) > 0.001 {
                    self.position = max(0, actual)
                }
                self.study.sample(self)
                self.savePosition(); self.updateNowPlaying()
            }
        }
    }
    func stop() {
        playbackGeneration &+= 1
        study.finish(self, reason: .close)
        audioStatus = nil
        studyItem = nil
        if let local = suppliedStore as? LocalPodcastLibrary, local.transcriptPlayback === self {
            local.transcriptPlayback = nil
        }
        studyTimingLoad?.cancel()
        studyTimingLoad = nil
        studyTimings = []
        pendingRestore = nil; awaitingStart = false
        savePosition(); player?.pause()
        if let ticker { player?.removeTimeObserver(ticker) }; ticker = nil
        observer = nil
        for token in [finished, failed, interrupted, routeChanged].compactMap({ $0 }) { NotificationCenter.default.removeObserver(token) }
        finished = nil; failed = nil; interrupted = nil; routeChanged = nil
        for (command, token) in commands { command.removeTarget(token) }; commands = []
        player = nil; episode = nil; account = nil; original = false; playing = false; position = 0; duration = 0; error = nil; lastSavedPosition = nil
        LongFormAudioCoordinator.deactivateAudioIfInactive()
        nowPlayingSession?.nowPlayingInfoCenter.nowPlayingInfo = nil
        nowPlayingSession = nil; seeking = false; holdsPausedSeek = false; ended = false; resumeAfterInterruption = false; seekGeneration += 1
    }
    /// Returns whether the position was written.
    @discardableResult private func savePosition(periodic: Bool = false) -> Bool {
        guard let account, let episode else { return false }
        // A completed episode starts at the beginning next time, including after a pause or stop.
        let saved = ended ? 0 : position
        // Highlight at word cadence without rewriting positions.json five times per second.
        if periodic, let lastSavedPosition, abs(saved - lastSavedPosition) < 5 { return false }
        store.savePosition(saved, account: account, id: episode.id, original: original)
        lastSavedPosition = saved
        return true
    }
    /// The recording that is playing was given another title.
    func retitle(_ title: String) {
        guard episode != nil, episode?.title != title else { return }
        episode?.title = title
        studyItem?.title = title
        updateNowPlaying()
    }
    private func updateNowPlaying() {
        guard let episode else { return }
        nowPlayingSession?.nowPlayingInfoCenter.nowPlayingInfo = [MPMediaItemPropertyTitle: PodcastRules.display(episode.title) ?? "Podcast lesson", MPMediaItemPropertyPlaybackDuration: duration, MPNowPlayingInfoPropertyElapsedPlaybackTime: position, MPNowPlayingInfoPropertyPlaybackRate: playing ? speed : 0]
    }
    // MediaPlayer can deliver headset or lock screen events off the main queue.
    // Read the event here and move only the requested action to the main actor.
    private func installCommands() {
        guard let center = nowPlayingSession?.remoteCommandCenter else { return }
        commands.append((center.playCommand, center.playCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in if self?.playing == false { self?.toggle(source: "remote") } }; return .success }))
        commands.append((center.pauseCommand, center.pauseCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in self?.pause(source: "remote") }; return .success }))
        // Some headsets send only the combined command.
        commands.append((center.togglePlayPauseCommand, center.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in self?.toggle(source: "remote") }; return .success }))
        for (command, delta) in [(center.skipForwardCommand, 15.0), (center.skipBackwardCommand, -15.0)] {
            command.preferredIntervals = [15]
            commands.append((command, command.addTarget { @Sendable [weak self] _ in Task { @MainActor in guard let self else { return }; self.seek(to: self.position + delta) }; return .success }))
        }
        commands.append((center.changePlaybackPositionCommand, center.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let time = event.positionTime
            guard time.isFinite else { return .commandFailed }
            Task { @MainActor in self?.seek(to: time) }; return .success
        }))
    }
}
