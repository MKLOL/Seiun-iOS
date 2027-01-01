//
//  VideoPlaybackController.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import ImageIO
import VLCKit
import VideoSnapshot
import AVFoundation
import ViewerCore

/// VLC reports encoded pixels. Keep layout, crops and subtitles in square display pixels.
nonisolated struct VideoDisplayGeometry: Equatable {
    let size: CGSize
    let rendererScale: CGSize
    private let encodedSize: CGSize
    private let orientation: VLCMediaOrientation

    init(pixels: CGSize, orientation: VLCMediaOrientation = .topLeft,
         pixelWidth: UInt32 = 1, pixelHeight: UInt32 = 1) {
        self.encodedSize = pixels
        self.orientation = orientation
        let aspect = pixelWidth > 0 && pixelHeight > 0 ? CGFloat(pixelWidth) / CGFloat(pixelHeight) : 1
        switch orientation {
        case .leftTop, .leftBottom, .rightTop, .rightBottom:
            size = CGSize(width: pixels.height, height: pixels.width * aspect)
            // The pinned iOS VLC renderer applies pixel aspect to the rotated width.
            // It belongs to the encoded width (now height). Correct the resulting
            // bars inside the drawable by the ratio of those two aspect ratios.
            let factor = aspect * aspect
            rendererScale = CGSize(width: max(1, 1 / factor), height: max(1, factor))
        default:
            size = CGSize(width: pixels.width * aspect, height: pixels.height)
            rendererScale = CGSize(width: 1, height: 1)
        }
    }

    /// The pinned VLC exports encoded pixels. A backend that has already swapped
    /// the axes of a non-square frame must not have the rotation applied twice.
    func snapshotOrientation(for snapshot: CGSize) -> CGImagePropertyOrientation {
        switch orientation {
        case .topRight: return .upMirrored
        case .bottomLeft: return .downMirrored
        case .bottomRight: return .down
        case .leftTop, .leftBottom, .rightTop, .rightBottom:
            if encodedSize.width != encodedSize.height, snapshot.width != snapshot.height,
               (encodedSize.width > encodedSize.height) != (snapshot.width > snapshot.height) { return .up }
            switch orientation {
            case .leftTop: return .leftMirrored
            case .leftBottom: return .left
            case .rightTop: return .right
            default: return .rightMirrored
            }
        default: return .up
        }
    }

    /// Both VLC snapshots and thumbnails use the unrotated source. Their normalized
    /// bounds need rotation/reflection only. Pixel aspect is already in the layout size.
    func displayCrop(_ source: PictureCrop) -> PictureCrop {
        let x = source.x, y = source.y, w = source.width, h = source.height
        let reflectedX = max(0, 1 - (x + w)), reflectedY = max(0, 1 - (y + h))
        switch orientation {
        case .topRight:    return PictureCrop(x: reflectedX, y: y, width: w, height: h)
        case .bottomLeft:  return PictureCrop(x: x, y: reflectedY, width: w, height: h)
        case .bottomRight: return PictureCrop(x: reflectedX, y: reflectedY, width: w, height: h)
        case .leftTop:     return PictureCrop(x: y, y: x, width: h, height: w)
        case .leftBottom:  return PictureCrop(x: y, y: reflectedX, width: h, height: w)
        case .rightTop:    return PictureCrop(x: reflectedY, y: x, width: h, height: w)
        case .rightBottom: return PictureCrop(x: reflectedY, y: reflectedX, width: h, height: w)
        default:           return source
        }
    }
}

/// One audio track of the open video, as the player's menu lists it.
nonisolated struct VideoAudioChoice: Identifiable, Equatable, Sendable {
    let id: Int
    let title: String
    let selected: Bool

    // Apply the choice before the decoder starts. Track indices are zero-based.
    static func mediaOption(saved: String) -> String {
        if let index = Int(saved), index >= 0 { return ":audio-track=\(index)" }
        return ":audio-language=ja,jpn,any"
    }

    static func preferredIndex(saved: String, languages: [String?]) -> Int? {
        if let index = Int(saved), languages.indices.contains(index) { return index }
        return languages.firstIndex { language in
            guard let code = language?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first else { return false }
            return code == "ja" || code == "jpn" || code == "japanese" || code == "日本語"
        }
    }
}

/// VLC can keep interpolating time when neither output queue is advancing.
/// Only monitor streams that demonstrated both kinds of output. A slideshow,
/// silent movie or audio-only file must not be restarted for missing counters.
nonisolated struct VideoOutputProgress {
    enum Action { case advance, hold, stalled }

    /// A rendered picture proves playback started, but says nothing about where it stopped.
    /// Keep the last position until the decoder has supplied a usable end time.
    static func isAtEnd(time: Double, duration: Double) -> Bool {
        duration.isFinite && duration > 0 && time.isFinite && time >= duration - 2
    }

    // The first decoder timestamp after resuming can trail VLC’s interpolated
    // pause position by a few tenths. Hold that position until output catches
    // up. Seek landings bypass this filter, and a large discontinuity must
    // resynchronize immediately instead of freezing progress.
    static func continuousTime(_ sample: Double, after displayed: Double, previousRaw: Double? = nil) -> Double {
        // A late callback can be newer than the last decoder timestamp but
        // behind the display. Only a real decoder jump can move us back.
        (previousRaw ?? displayed) - sample > 0.5 ? sample : max(displayed, sample)
    }

    private var frames = 0
    private var buffers = 0
    private var lastOutput: TimeInterval?

    mutating func sample(frames: Int, buffers: Int, at now: TimeInterval) -> Action {
        guard frames > 0, buffers > 0 else {
            lastOutput = nil
            return .advance
        }
        guard let previous = lastOutput, frames == self.frames, buffers == self.buffers else {
            self.frames = frames
            self.buffers = buffers
            lastOutput = now
            return .advance
        }
        // VLC publishes counters in batches. Keep the scrubber smooth between normal updates.
        if now - previous < 0.35 { return .advance }
        return now - previous >= 2.5 ? .stalled : .hold
    }
}

/// Only armed on return from background. VLC can advance its audio clock
/// normally while the previously paused picture stays frozen.
nonisolated struct VideoWakeOutput {
    enum Action: Equatable { case waiting, recovered, unmonitored, stalled(position: Double) }
    let canRetry: Bool
    private var first: (frames: Int, buffers: Int, time: TimeInterval)?
    private var previous: (frames: Int, buffers: Int, time: TimeInterval)?
    private var lastPicture: (position: Double, time: TimeInterval)?
    private var audioUpdates = 0

    init(canRetry: Bool) { self.canRetry = canRetry }

    mutating func sample(monitoring: Bool, frames: Int, buffers: Int, position: Double, at now: TimeInterval,
                         frameRate: @autoclosure () -> Double, silent: @autoclosure () -> Bool) -> Action {
        guard monitoring else {
            self = Self(canRetry: canRetry)
            return .waiting
        }
        defer { previous = (frames, buffers, now) }
        // Don't count gaps between polls or a reset of VLC's counters as a stall.
        guard let start = first, let prior = previous, now - prior.time <= 1.5,
              frames >= prior.frames, buffers >= prior.buffers else {
            first = (frames, buffers, now)
            lastPicture = (position, now)
            audioUpdates = 0
            return .waiting
        }
        if frames > prior.frames {
            lastPicture = (position, now)
            audioUpdates = 0
            // A single burst of queued preview frames does not confirm recovery.
            if now - start.time >= 1, frames - start.frames >= 3,
               buffers > start.buffers || (buffers == 0 && silent()) { return .recovered }
        } else if buffers > prior.buffers {
            audioUpdates += 1
            guard let lastPicture, now - lastPicture.time >= 6, audioUpdates >= 4 else { return .waiting }
            // Only inspect the selected track on suspicion of a stall. Exclude
            // audio-only, unknown-rate and slideshow media.
            let rate = frameRate()
            guard rate.isFinite, rate >= 5 else { return .unmonitored }
            return .stalled(position: lastPicture.position)
        }
        return .waiting
    }
}

/// VLCKit can report an unchanged timestamp for almost two seconds after a
/// rate change and a quick pause. Bridge only intervals confirmed by *both*
/// outputs. No timer-only progress while the movie is paused or buffering.
nonisolated struct VideoOutputClock {
    private var raw: Double?
    private var anchor: (frames: Int, buffers: Int, when: TimeInterval)?

    // A quick pause can straddle a single stale decoder timestamp. Preserve
    // its identity so resuming cannot rewind to it, but discard elapsed time.
    mutating func interrupt() { anchor = nil }

    mutating func position(_ sample: Double, after displayed: Double, rate: Double, duration: Double,
                           frames: Int, buffers: Int, at now: TimeInterval?) -> Double {
        let previousRaw = raw
        raw = sample
        let fallback = VideoOutputProgress.continuousTime(sample, after: displayed, previousRaw: previousRaw)
        guard let now, frames > 0, buffers > 0, rate.isFinite, rate > 0 else {
            interrupt()
            return fallback
        }
        let previous = anchor
        anchor = (frames, buffers, now)
        guard sample == previousRaw, let previous else { return fallback }
        let elapsed = now - previous.when
        guard elapsed > 0, elapsed <= 0.35, frames >= previous.frames, buffers >= previous.buffers else {
            return fallback
        }
        guard frames > previous.frames, buffers > previous.buffers else {
            anchor = previous // counters can be published in different batches
            return fallback
        }
        let estimate = min(displayed + elapsed * rate, sample + 2.5 * rate)
        return max(fallback, duration > 0 ? min(estimate, duration) : estimate)
    }
}

/// VLC queues both commands. An immediate Play can arrive before Pause has
/// settled, leaving the decoder paused despite the last user action.
nonisolated struct VideoResumeRequest {
    enum Action: Equatable { case waitForOutput, confirmed, retryPlay(preview: Int32?), stalled }
    var started: TimeInterval
    let studyPause: Bool
    var playSentAt: TimeInterval?
    // A play lost to an in-flight pause may also lose its paired preview seek.
    var previewTarget: Int32?
    private(set) var retried = false

    // Time spent inactive cannot diagnose a lost Play. Preserve the command,
    // including whether audio activation dispatched it and any previous retry.
    mutating func resumeMonitoring(at now: TimeInterval) {
        started = now
        if playSentAt != nil { playSentAt = now }
    }

    mutating func observe(playing: Bool, paused: Bool, at now: TimeInterval) -> Action {
        // While the audio session is activating, VLC can still report the
        // playing state that preceded Pause. It cannot acknowledge this Play.
        guard let playSentAt else { return now - started >= 3 ? .stalled : .waitForOutput }
        let elapsed = now - playSentAt
        if playing && elapsed >= 0.1 { return .confirmed }
        if elapsed >= 3 { return .stalled }
        if studyPause, paused, elapsed >= 0.15, !retried {
            retried = true
            return .retryPlay(preview: previewTarget)
        }
        return .waitForOutput
    }
}

/// Only an audio-backed seek while paused needs a fresh playing queue.
/// Keep the last requested millisecond even after the preview has landed.
nonisolated struct VideoPausedPreview {
    private var position: Int32?
    private(set) var awaitingDispatch = false

    mutating func seek(to milliseconds: Int32, wantsPlayback: Bool, resume: VideoResumeRequest?,
                       hasAudio: @autoclosure () -> Bool, paused: Bool = false) {
        let waitingForPlay = resume != nil && resume?.playSentAt == nil
        position = (!wantsPlayback || waitingForPlay) && hasAudio() ? milliseconds : nil
        awaitingDispatch = paused && !wantsPlayback && position != nil
    }

    #if SEIUN_MAC_BUILD
    mutating func holdForPlayback(at milliseconds: Int32) {
        if position == nil { position = milliseconds }
    }
    #endif

    mutating func takeForPreview() -> Int32? {
        guard awaitingDispatch else { return nil }
        awaitingDispatch = false
        return position
    }

    // A dispatched Play consumes the preview. If Pause gets there before
    // VLC even leaves the paused state, the next user Play still needs it.
    // Never wind back a decoder that already resumed between clock polls.
    mutating func interruptPlay(_ request: inout VideoResumeRequest?, stillPaused: @autoclosure () -> Bool) {
        defer { request = nil }
        guard position == nil, let target = request?.previewTarget, stillPaused() else { return }
        position = target
    }

    mutating func discardSeek(_ request: inout VideoResumeRequest?) {
        awaitingDispatch = false
        position = nil
        request?.previewTarget = nil
    }

    mutating func takeForPlay() -> Int32? {
        awaitingDispatch = false
        defer { position = nil }
        return position
    }
}

nonisolated enum VideoSubtitleSize {
    #if SEIUN_MAC_BUILD
    static let range = 18.0...96.0
    #else
    static let range = 18.0...46.0
    #endif

    // The standard and local Mac builds may open the same movie library.
    // Limit the display without changing another build's saved preference.
    static func displayed(_ value: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : 28
    }
}

@MainActor @Observable
final class VideoPlaybackController: NSObject {
    static let shared = VideoPlaybackController()
    // Raw VLC messages can include file paths. Keep typed Diagnostics only.
    // A paused seek has just one picture to show. VLC a28 can discard it
    // as late against the old pause clock, leaving the previous image visible.
    private static let videoOptions = ["--quiet", "--no-drop-late-frames"]
    private static let videoLibrary: VLCLibrary = VLCLibrary(options: videoOptions)
    #if DEBUG
    // Only an explicit, isolated device run may use the system audio output in a test.
    private static let testSystemAudio = HoshiAutomation.isDeviceAcceptance
        && ProcessInfo.processInfo.environment["HOSHI_TEST_VIDEO_AUDIO"] == "1"
    private static let silentTestAudio = VideoDefaults.isTestRun && !testSystemAudio
    private static let silentTestLibrary: VLCLibrary = {
        // Discard decoded audio before it reaches a device. A mute flag alone did not
        // reliably silence test playback. `none` prevents fallback to a real output.
        // Keep avcodec for DTS speed changes on the dummy audio output. Prefer
        // dav1d for AV1 when VideoToolbox declines it.
        VLCLibrary(options: videoOptions + ["--aout=adummy,none", "--codec=videotoolbox,dav1d,avcodec,any"])
    }()
    #endif
    /// The library the player itself uses, so auxiliary decoding stays silent in test runs.
    private static var activeLibrary: VLCLibrary {
        #if DEBUG
        if silentTestAudio { return silentTestLibrary }
        #endif
        return videoLibrary
    }
    private static func makePlayer() -> VLCMediaPlayer {
        let player = VLCMediaPlayer(library: activeLibrary)
        #if DEBUG
        if silentTestAudio { player.audio?.isMuted = true }
        #endif
        player.timeChangeUpdateInterval = 0.1
        return player
    }
    private static var isSilentTest: Bool {
        #if DEBUG
        return silentTestAudio
        #else
        return false
        #endif
    }
    private func beginAudioSession() {
        LongFormAudioCoordinator.shared.begin(owner: audioOwner) { [weak self] in self?.pause() }
        #if DEBUG
        // Exercise the real audio session and output queue without requesting audible test speech.
        player.audio?.isMuted = VideoDefaults.isTestRun
        #else
        player.audio?.isMuted = false
        #endif
    }
    private func activateAudioSessionAsync() async throws {
        beginAudioSession()
        guard !Self.isSilentTest else { return }
        try await LongFormAudioCoordinator.activateAudio(category: .playback, mode: .moviePlayback)
    }
    private func activateAudioSessionInBackground(then onReady: (@MainActor @Sendable () -> Void)? = nil) {
        beginAudioSession()
        guard !Self.isSilentTest else { onReady?(); return }
        let session = sessionID, revision = pauseRevision
        LongFormAudioCoordinator.activateAudio(category: .playback, mode: .moviePlayback) { [weak self] failure in
            guard let self, self.sessionID == session, self.pauseRevision == revision else { return }
            if let failure {
                SupportLog.record(.videoFailed)
                Diagnostics.failure("playback.audio_activation_failed", failure)
                self.pause()
                self.error = "Audio is unavailable. Press Play to try again."
                return
            }
            onReady?()
        }
    }
    private var storedPlayer: VLCMediaPlayer?
    private(set) var player: VLCMediaPlayer {
        get {
            if let storedPlayer { return storedPlayer }
            let player = Self.makePlayer()
            storedPlayer = player
            return player
        }
        set { storedPlayer = newValue }
    }
    private(set) var time = 0.0 {
        didSet { syncDisplayedCues() }
    }
    private(set) var duration = 0.0
    @ObservationIgnored let videoStudy = MediaStudy()
    @ObservationIgnored private var videoStudyActive = true
    @ObservationIgnored private var viewingVideoStatistics = false

    private var trackingVideoStudy: Bool {
        movie != nil && videoStudyActive && !viewingVideoStatistics && !suspendedForBackground && !externalUnavailable
    }

    func prepareVideoStatistics(in library: VideoLibraryStore) {
        videoStudy.load(from: VideoDefaults.isTestRun ? nil : library.root.appendingPathComponent("VideoStudy.json"))
        videoStudy.episodes.configure(root: library.root)
    }

    func setViewingVideoStatistics(_ visible: Bool) {
        guard viewingVideoStatistics != visible else { return }
        viewingVideoStatistics = visible
        if visible {
            videoStudy.episodes.suspend("statistics")
            videoStudy.finish(reset: false)
        } else { resumeEpisode() }
    }

    private func resumeEpisode() {
        guard trackingVideoStudy, let movie else { return }
        if reachedEnd && videoStudy.episodes.hasSession {
            videoStudy.episodes.sample(movie: movie, position: time, duration: duration, rate: speed, phase: .paused)
        } else if hasStarted {
            sampleEpisode(playing: isPlaying && pendingSeek == nil && resumeTime == nil)
        }
    }

    func recordVideoEvent(_ kind: MediaEpisodeEvent, cue: SubtitleCue? = nil, source: String? = nil, value: Double? = nil) {
        guard trackingVideoStudy || kind == .cardSent || kind == .cardFailure else { return }
        // The dashboard and episode journal must agree, including archive views
        // and overlapping lines. Aggregates work even with detailed recording off.
        if kind == .wordTap || kind == .translationView {
            videoStudy.activity(lookup: kind == .wordTap, translation: kind == .translationView)
        }
        // The final subtitle can still be studied after the decoder stops. Start a
        // separate session on intentional study, never just for closing the player.
        if reachedEnd, let movie, !videoStudy.episodes.hasSession,
           [.wordTap, .translationOpen, .translationHistory, .subtitleList, .frameTranslation,
            .subtitleJump, .translationReplay, .seek, .cardAttempt].contains(kind) {
            videoStudy.episodes.sample(movie: movie, position: time, duration: duration, rate: speed, phase: .paused)
        }
        videoStudy.episodes.record(kind, position: time, cue: cue, source: source, value: value)
    }

    func recordVideoInput(_ source: String) {
        noteVideoStudyActivity()
        recordVideoEvent(.input, source: source)
    }

    private func sampleEpisode(playing: Bool) {
        guard trackingVideoStudy, hasStarted, let movie else { return }
        let phase: MediaEpisodeHistory.Phase = playing ? .playing
            : (!wantsPlayback && !isOpening && !reachedEnd ? .paused : .waiting)
        videoStudy.episodes.sample(movie: movie, position: time, duration: duration, rate: speed,
                                   phase: phase, cues: displayedCues, subtitleTime: SubtitleTrack.subtitleTime(at: time, delay: delay))
    }
    func noteVideoStudyActivity() {
        if trackingVideoStudy { videoStudy.activity() }
    }
    func setVideoStudyActive(_ active: Bool) {
        guard videoStudyActive != active else { return }
        videoStudyActive = active
        if !active {
            videoStudy.episodes.suspend("inactive")
            videoStudy.finish(reset: false)
        } else {
            // Inactive can last longer than the watchdog even when the scene
            // never enters background (for example, during a system prompt).
            outputProgress = VideoOutputProgress()
            outputClock.interrupt()
            firstAudioWithoutPicture = nil
            let now = ProcessInfo.processInfo.systemUptime
            stoppedWhileStartingAt = nil
            stopDeadline = nil
            if resumeTime != nil { resumeQueuedAt = now }
            resumeRequest?.resumeMonitoring(at: now)
            resumeEpisode()
        }
    }

    private(set) var isPlaying = false
    private(set) var isOpening = false
    private(set) var hasVideo = false
    private(set) var geometry = VideoDisplayGeometry(pixels: .zero)
    var videoSize: CGSize { geometry.size }
    @ObservationIgnored private var measuredVideoPixels: CGSize?
    // VLC output submissions are distinct from compositor-visible frames. Keep both decode
    // and output counters so device logs can separate decoder stalls from rendering stalls.
    /// Decoder counters feed diagnostics and the DEBUG test status only; no view observes them.
    @ObservationIgnored private(set) var decodedPictures = 0
    @ObservationIgnored private(set) var displayedPictures = 0
    @ObservationIgnored private(set) var lostPictures = 0
    @ObservationIgnored private(set) var latePictures = 0
    @ObservationIgnored private(set) var decodedAudioBlocks = 0
    @ObservationIgnored private(set) var playedAudioBuffers = 0
    var videoTestStatus: String {
        #if DEBUG
        if VideoDefaults.isTestRun {
            // Counters are deliberately unobserved in production. Refresh this test probe with the clock.
            let env = HoshiAutomation.fixtureEnvironment
            if env["HOSHI_UI_TESTING_VIDEO_SAMPLE"] == "1" || env["HOSHI_UI_TESTING_VIDEO_ANKI"] == "1"
                || env["HOSHI_UI_TESTING_VIDEO_TRANSLATIONS"] == "history"
                || env["HOSHI_UI_TESTING_VIDEO_OUTPUT"] == "1" { _ = time }
            return ", decoded:\(decodedPictures) displayed:\(displayedPictures) lost:\(lostPictures) late:\(latePictures) audio:\(decodedAudioBlocks) played:\(playedAudioBuffers) session:\(sessionID.uuidString)"
        }
        #endif
        return ""
    }
    var error: String? {
        didSet { if error != nil && error != oldValue { logStatus("playback.error_shown", level: "error") } }
    }
    var track: SubtitleTrack? {
        didSet {
            if oldValue?.fingerprint != track?.fingerprint {
                #if SEIUN_MAC_BUILD
                subtitleTranslations = nil
                subtitleTranslationError = nil
                #endif
                videoStudy.resetPass()
                videoStudy.episodes.resetCues()
                recordVideoEvent(.trackChanged)
            }
            previousSubtitleTarget = nil
            subtitlePreparation?.cancel()
            preparedFurigana.clear()
            subtitlePreparation = track.map { track in
                Task { [preparedFurigana] in await preparedFurigana.prepare(track.cues) }
            }
            syncDisplayedCues()
        }
    }
    @ObservationIgnored private let preparedFurigana = PreparedFurigana()
    @ObservationIgnored private var subtitleLoading: Task<Void, Never>?
    @ObservationIgnored private var subtitlePreparation: Task<Void, Never>?
    func subtitleTokens(for cue: SubtitleCue) -> [RubyToken] { preparedFurigana.tokens(for: cue) }
    var delay = 0.0 {
        didSet { syncDisplayedCues() }
    }
    var speed = 1.0
    var fontSize = 28.0
    var showFurigana = true
    var subtitleInset = MovieState.defaultSubtitleInset
    private(set) var subtitleInsetAdjusted = false
    var subtitleOpacity = 0.58
    /// Global display preference; movies never override it. Opening or closing leaves it alone.
    var keepLastSubtitle = VideoDefaults.keepLastSubtitle {
        didSet { syncDisplayedCues() }
    }
    /// Visible part of the frame and an extra zoom, for bars encoded into the video itself.
    private(set) var crop = PictureCrop.full
    private(set) var zoom = 1.0
    var pictureStatus: String?
    /// Set when first-play detection cropped the picture; the player shows it until dismissed,
    /// undone, adjusted, or the movie changes. A scan that finds no bars changes nothing and stays silent.
    var pictureNotice: PictureCrop?
    var movie: LocalMovie?
    private var scopedURL: URL?
    private var hasScope = false
    private var externalAccess: ExternalVideoAccess?
    private var externalUnavailable = false
    @ObservationIgnored private var lastExternalCheck = 0.0
    private var sessionID = UUID()
    private let audioOwner = UUID()
    var playbackSessionID: UUID { sessionID }
    private var openingTask: Task<Void, Never>?
    @ObservationIgnored private var pictureDetection = VideoPictureDetection()
    private var store: VideoLibraryStore?
    private var resumeTime: Double?
    private var pendingSeek: PlaybackSeek?
    @ObservationIgnored private var pausedPreview = VideoPausedPreview()
    // Subtitle playback keeps its chosen boundary until decoding reaches it, even if a seek lands early.
    @ObservationIgnored private var previousSubtitleTarget: Double?
    @ObservationIgnored private var lastSavedTime = -1.0
    @ObservationIgnored private var seekRevision = 0
    /// A seek immediately moves the subtitle clock but the decoder may still show the old frame.
    var settledSeekRevision: Int? { pendingSeek == nil && resumeTime == nil ? seekRevision : nil }
    @ObservationIgnored private var playbackAccount: String?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var quietTicks = 0
    var pollingInterval: TimeInterval? { timer?.timeInterval }
    private var audioSelectionApplied = false
    private(set) var audioTrackRevision = 0
    // selectTrack is asynchronous, particularly on paused decoders. The menu
    // and both mining paths must agree on the requested track from the same tap.
    @ObservationIgnored private var chosenAudioTrack: VideoSentenceTrack?
    private func selectedTrack(in tracks: [VLCMediaPlayer.Track]) -> VideoSentenceTrack? {
        if let chosenAudioTrack {
            // A hidden movie can release VLC's tracks while its study window stays open.
            if tracks.isEmpty { return chosenAudioTrack }
            if VideoSentenceTrack(tracks: tracks, index: chosenAudioTrack.index) == chosenAudioTrack {
                return chosenAudioTrack
            }
        }
        return VideoSentenceTrack(tracks: tracks, index: tracks.firstIndex { $0.isSelected })
    }
    var studyAudioTrack: VideoSentenceTrack? {
        guard movie != nil else { return nil }
        _ = audioTrackRevision
        return selectedTrack(in: player.audioTracks)
    }
    private var wantsPlayback = false {
        didSet { if wantsPlayback && !oldValue { store?.studyMarks.stop() } }
    }
    private var awaitingPlaybackStart = false
    private var hasStarted = false
    @ObservationIgnored private var stoppedWhileStartingAt: TimeInterval?
    private var restartAfterStop = false
    @ObservationIgnored private var stopDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var awaitingReplayAudio = false
    /// One cold start is queued until VLC reports playing or paused. During
    /// that interval, the last Play/Pause intent controls the first tick.
    @ObservationIgnored private var decoderStarting = false
    private var resumeQueuedAt = 0.0
    @ObservationIgnored private var lastDiagnosticState = ""
    @ObservationIgnored private(set) var lastDiagnosticTick = 0.0
    @ObservationIgnored private var sessionObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var resumeAfterInterruption = false
    /// A pause after a popup opened supersedes that popup’s permission to resume.
    @ObservationIgnored private(set) var pauseRevision = 0
    private var suspendedForBackground = false
    var isBackgroundSuspended: Bool { suspendedForBackground }
    private struct AnkiSwitch {
        let requested = ContinuousClock.now
        var launching = true
        var savedPosition: Versioned<Double>?
    }
    @ObservationIgnored private var ankiSwitch: AnkiSwitch?
    /// Keep recovery position and EOF semantics until explicit Play. A live
    /// foreground preview can then become the active decoder without a second open.
    private var needsFreshPlaybackAfterRecovery = false
    /// The movie played to its end and no other place was chosen since, so Play starts it over.
    private var reachedEnd = false
    /// A foreground recovery replaces the native container as well as VLC's decoder.
    private(set) var videoSurfaceID = UUID()
    @ObservationIgnored private var attachedSurfaceID: UUID?
    @ObservationIgnored private var attachedMovieID: String?
    @ObservationIgnored private var hadAttachedSurface = false
    /// Playback progress is written to the library index this often, and always on pause, close,
    /// background, and end.
    static let periodicSaveInterval = 30.0
    /// The user's intent, which VLC may not have caught up with yet (opening, buffering, a pause
    /// requested mid-open). Popups capture this rather than the decoder's momentary state.
    var intendsToPlay: Bool { wantsPlayback }

    override init() {
        super.init()
    }
    var activeCues: [SubtitleCue] { track?.active(at: time, delay: delay) ?? [] }
    /// Each visible cue owns a WebKit view. A mistimed file can put thousands
    /// of lines on one frame. Keep every cue accessible in the subtitle list.
    static let maximumDisplayedCues = 8
    /// Stored so SwiftUI only re-renders when the active cue set actually changes, not at 10 Hz.
    private(set) var displayedCues: [SubtitleCue] = []

    // The menu can browse completed lines even when lingering captions are off.
    // Track the first boundary separately so it does not observe every clock tick.
    private var hasStartedSubtitle = false
    func canBrowseRecentSubtitles(loadedTrack: String?) -> Bool {
        hasStartedSubtitle && loadedTrack == track?.fingerprint
    }
    #if SEIUN_MAC_BUILD
    /// Both windows read the same merged track. Nil means it hasn't loaded yet.
    var subtitleTranslations: [String: String]?
    var subtitleTranslationError: String?
    var translationWindowCommandsEnabled = false
    // macOS may hide the movie in another full-screen tab. Reading can
    // continue, but Play and seek require the movie's foreground renderer.
    var allowsTranslationWindowControls: Bool {
        translationWindowCommandsEnabled && !isBackgroundSuspended
    }
    /// Dismissing a file error does not make its subtitle track seekable.
    var canReplayStudySubtitle: Bool {
        allowsTranslationWindowControls && error == nil && !isOpening &&
            !externalUnavailable && storedPlayer?.media != nil
    }
    // The window can stay open across movies. Its own scene owns this lifetime.
    var translationWindowOpen = false {
        didSet { syncStudyFrame() }
    }

    // The study panel retains the most recent dialogue through gaps, even when the
    // movie hides it. Only invalidate the second window when its lines change.
    private(set) var studyFrame = StudyWindowFrame()

    private func syncStudyFrame() {
        guard translationWindowOpen else {
            studyFrame = StudyWindowFrame()
            return
        }
        let recent = displayedCues.isEmpty && !keepLastSubtitle
            ? track?.active(at: time, delay: delay, keepLast: true, limit: Self.maximumDisplayedCues) ?? []
            : displayedCues
        if let next = studyFrame.updated(track: track, time: time, delay: delay, cues: recent) {
            studyFrame = next
        }
    }
    #endif
    private func syncDisplayedCues() {
        let next = track?.active(at: time, delay: delay, keepLast: keepLastSubtitle,
                                 limit: Self.maximumDisplayedCues) ?? []
        if displayedCues != next { displayedCues = next }
        let started = track?.cues.first.map { $0.start <= SubtitleTrack.subtitleTime(at: time, delay: delay) } ?? false
        if started != hasStartedSubtitle { hasStartedSubtitle = started }
        #if SEIUN_MAC_BUILD
        if translationWindowOpen { syncStudyFrame() }
        #endif
    }
    /// A foreground preview can supply a paused frame. A position received
    /// meanwhile from another device takes priority over that stale frame.
    nonisolated static func openTime(_ state: MovieState, recovering: Double?) -> Double {
        if let recovering, state.position.writer != "book-sync" { return recovering }
        return VideoProgress.resumeTime(state)
    }

    func open(_ movie: LocalMovie, store: VideoLibraryStore, autoplay: Bool = true, position: Double? = nil) {
        Diagnostics.record("playback.open_requested", ["movie": .id(movie.id), "external": .flag(movie.isExternal)])
        let retiringPlayer = player
        // SwiftUI can mount the next cover before dismissing the old one.
        // Don't bind a new movie to the previous cover's retiring renderer.
        if let attachedMovieID, attachedMovieID != movie.id, attachedSurfaceID == videoSurfaceID {
            videoSurfaceID = UUID()
        }
        let reuseDrawable = attachedSurfaceID == videoSurfaceID
        let drawable = reuseDrawable ? retiringPlayer.drawable : nil
        let hadSurface = hadAttachedSurface
        // Replacing VLC to recover a frame doesn't start a new viewing session.
        close(preserveSurfaceTracking: true, recoveringEpisode: position != nil && self.movie?.id == movie.id)
        // Each session gets its own VLC clock/state; events from a stopped movie
        // cannot mutate the next movie's position or playback state.
        player = Self.makePlayer()
        player.drawable = drawable
        hadAttachedSurface = hadSurface
        if !reuseDrawable { attachedSurfaceID = nil; attachedMovieID = nil }
        self.movie = movie; self.store = store
        // A paused open still starts a decoder that competes with media extraction.
        store.studyMarks.stop()
        prepareVideoStatistics(in: store)
        sessionID = UUID()
        lastDiagnosticState = ""; lastDiagnosticTick = 0
        observeAudioSession()
        let openedSession = sessionID
        let openedPictures = pictureDetection
        let waitForOpenedPlayer: @MainActor @Sendable () async -> Void = { [openedPlayer = player] in
            await Self.waitForStop(openedPlayer)
        }
        let account = store.progressSync.config?.account ?? store.progressJournal.owners[movie.id]
        let position = playbackAccount == account ? position : nil
        playbackAccount = account
        let state = store.state(for: movie)
        let openingSeekRevision = seekRevision
        duration = state.duration.value
        time = position ?? VideoProgress.resumeTime(state)
        delay = state.delay.value; speed = state.speed.value; fontSize = VideoSubtitleSize.displayed(state.fontSize.value)
        showFurigana = state.furigana?.value ?? true
        subtitleInset = state.effectiveSubtitleInset
        subtitleInsetAdjusted = (state.subtitleInset?.date ?? .distantPast) != .distantPast
        crop = state.crop?.value ?? .full; pictureStatus = nil; pictureNotice = nil
        zoom = min(1.5, max(1, (state.zoom?.value ?? 1).isFinite ? state.zoom?.value ?? 1 : 1))
        subtitleOpacity = min(1, max(0, (state.subtitleOpacity?.value ?? 0.58).isFinite ? state.subtitleOpacity?.value ?? 0.58 : 0.58))
        lastSavedTime = time
        reloadSubtitles()
        wantsPlayback = autoplay; awaitingPlaybackStart = true; isOpening = true
        if autoplay {
            LongFormAudioCoordinator.shared.begin(owner: audioOwner) { [weak self] in self?.pause() }
        }
        openingTask = Task { [self] in
            guard sessionID == openedSession, !Task.isCancelled else { return }
            do {
                // Run the bounded pull alongside subtitle parsing and player teardown.
                let refresh = Task {
                    await store.progressSync.beforeOpening(store, id: movie.id)
                }
                defer { refresh.cancel() }
                // Finish the prior audio/video teardown before activating a new session.
                // The independent retirement task below owns its player/grants if this open
                // is cancelled while waiting.
                let deadline = ContinuousClock.now + Self.stopLimit
                while !Self.isStopped(retiringPlayer), .now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                // Prepare the first line before starting the clock. A long subtitle file
                // can be parsed while VLC tears down the previous session.
                while let loading = subtitleLoading, sessionID == openedSession, !Task.isCancelled {
                    await loading.value
                }
                guard sessionID == openedSession, !Task.isCancelled else { return }
                let url: URL
                if movie.isExternal {
                    let access = try await store.prepareExternalVideo(movie) { [weak self] completion in
                        Task { @MainActor in
                            if let self, self.sessionID == openedSession { self.externalVideoBecameUnavailable() }
                            let scan = openedPictures.cancel()
                            await waitForOpenedPlayer()
                            await scan?.value
                            completion()
                        }
                    }
                    guard sessionID == openedSession, !Task.isCancelled, !externalUnavailable else { access.close(); return }
                    externalAccess = access; url = access.url
                } else {
                    url = try store.resolve(movie)
                    hasScope = url.startAccessingSecurityScopedResource()
                }
                scopedURL = url
                logStatus("playback.source_resolved")
                guard VideoLibraryStore.canRead(url) else {
                    throw NSError(domain: "HoshiVideo", code: 1, userInfo: [NSLocalizedDescriptionKey: "The video is unavailable. Download it in Files/Dropbox, then open it again to reconnect it."])
                }
                await refresh.value
                guard sessionID == openedSession, !Task.isCancelled else { return }
                if seekRevision == openingSeekRevision {
                    let latest = store.state(for: movie)
                    duration = latest.duration.value
                    time = Self.openTime(latest, recovering: position)
                    lastSavedTime = time
                }
                // After foreground recovery rotates videoSurfaceID, wait briefly for SwiftUI to mount
                // the replacement VLCVideoContainer before starting VLC so output never binds to a dying view.
                if hadAttachedSurface && attachedSurfaceID != videoSurfaceID {
                    for _ in 0..<25 where attachedSurfaceID != videoSurfaceID {
                        try await Task.sleep(for: .milliseconds(20))
                        guard sessionID == openedSession, !Task.isCancelled else { return }
                    }
                }
                let reader = await Self.movieReader(url, id: movie.id)
                guard sessionID == openedSession, !Task.isCancelled else { return }
                guard let media = VLCMedia(url: url) else { throw CocoaError(.fileReadUnknown) }
                if reader != .standard { media.addOption(":demux=avformat") }
                if softwareDecodeForMovie == movie.id {
                    media.addOption(":no-hw-dec")
                    media.addOption(":codec=avcodec,any")
                }
                if reader == .trimmed { media.addOption(":avformat-options={advanced_editlist=0}") }
                media.addOption(VideoAudioChoice.mediaOption(saved: store.state(for: movie).audioTrack.value))
                media.addOption(":sub-track=-1")
                media.addOption(":no-sub-autodetect-file")
                // The reader and replacement surface can take time to prepare. Activate
                // only once those awaits are over, using the most recent Play intent.
                while wantsPlayback {
                    let revision = pauseRevision
                    do { try await activateAudioSessionAsync() }
                    catch {
                        guard sessionID == openedSession, !Task.isCancelled else { return }
                        if revision != pauseRevision { continue }
                        SupportLog.record(.videoFailed)
                        Diagnostics.failure("playback.audio_activation_failed", error)
                        finishPlayback(failed: false)
                        self.error = "Audio is unavailable. Press Play to try again."
                        return
                    }
                    guard sessionID == openedSession, !Task.isCancelled else { return }
                    if revision == pauseRevision { break }
                }
                player.media = media
                SupportLog.record(.videoOpened)
                isOpening = true; audioSelectionApplied = false
                // A fresh decoder is already at zero. Seeking there flushes its first frames,
                // and waiting for a seekable flag can freeze the clock on unindexed media.
                // Read time *after* the awaits so a scrub during opening is not lost.
                resumeTime = time > 0 ? time : nil
                resumeQueuedAt = ProcessInfo.processInfo.systemUptime
                if !wantsPlayback { player.audio?.isMuted = true }
                startDecoder()
                // The supplied intro fills all four edges. Never start a second
                // decoder for its first-play black-bar scan.
                if reader != .welcome { detectPictureAutomatically(state: state, session: openedSession) }
                logStatus("playback.decoder_start")
                startPolling()
                if wantsPlayback { VideoPlayerChrome.idleDisabled(true) }
            } catch {
                Diagnostics.failure("playback.open_failed", error, ["session": .id(openedSession.uuidString)])
                guard sessionID == openedSession, !Task.isCancelled else { return }
                if movie.isExternal {
                    externalVideoBecameUnavailable(message: (error as NSError).domain == "HoshiVideo" && (error as NSError).code == 3
                                                  ? error.localizedDescription : ExternalVideoAccess.reconnectMessage)
                } else {
                    // Keep the movie, so Play can try again once the file is back.
                    SupportLog.record(.videoFailed)
                    finishPlayback(failed: false)
                    self.error = error.localizedDescription
                }
            }
        }
    }
    /// A new picker grant for the same fingerprint reconnects the existing player and its saved state.
    func refreshMovie(_ current: LocalMovie) {
        guard let movie, current.id == movie.id else { return }
        if externalUnavailable || current.bookmark != movie.bookmark || current.localVideoFile != movie.localVideoFile {
            guard let store else { return }
            let resume = externalUnavailable || intendsToPlay
            open(current, store: store, autoplay: resume)
        } else { reloadSubtitles() }
    }
    private func externalVideoBecameUnavailable(message: String = ExternalVideoAccess.reconnectMessage) {
        guard movie?.isExternal == true, !externalUnavailable else { return }
        videoStudy.episodes.finish(.playbackError, position: time)
        videoStudy.finish()
        SupportLog.record(.videoFailed)
        logStatus("playback.external_unavailable", level: "error")
        // Freeze the last good clock before VLC clears it during an I/O failure or forced unmount.
        saveProgress(force: true)
        pauseRevision &+= 1
        externalUnavailable = true; resumeAfterInterruption = false
        openingTask?.cancel(); openingTask = nil
        pictureDetection.cancel()
        previousSubtitleTarget = nil
        wantsPlayback = false; awaitingPlaybackStart = false; isPlaying = false; isOpening = false
        pendingSeek = nil; resumeTime = nil; restartAfterStop = false
        resumeRequest = nil; pausedPreview = VideoPausedPreview()
        player.stop(); timer?.invalidate(); timer = nil
        releaseAudioSession()
        error = message; VideoPlayerChrome.idleDisabled(false)
    }
    func reloadSubtitles() {
        subtitleLoading?.cancel()
        subtitleLoading = nil
        guard let movie, let store else { return }
        guard let current = store.movies.first(where: { $0.id == movie.id }),
              let filename = current.subtitleFile else { track = nil; return }
        let session = sessionID
        subtitleLoading = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result: Result<SubtitleTrack?, Error>
            do { result = .success(try await store.loadTrack(for: current)) }
            catch { result = .failure(error) }
            guard !Task.isCancelled, let self, self.sessionID == session else { return }
            // An attachment may have replaced this file while it was being parsed.
            guard store.movies.first(where: { $0.id == current.id })?.subtitleFile == filename else {
                self.reloadSubtitles()
                return
            }
            self.subtitleLoading = nil
            switch result {
            case .success(let parsed):
                self.track = parsed
            case .failure(let error):
                self.track = nil
                self.error = "The Japanese subtitles could not be read. Playback will continue without them. \(error.localizedDescription)"
            }
        }
    }
    /// Only the AnkiMobile URL launch can preserve a decoder. A failed launch, Split View,
    /// or a later manual app switch must not give an unrelated background event this treatment.
    func openAnkiMobile(_ open: @MainActor () async -> Bool) async -> Bool {
        let request = AnkiSwitch()
        ankiSwitch = request
        let opened = await open()
        if ankiSwitch?.requested == request.requested {
            if opened { ankiSwitch?.launching = false }
            else { ankiSwitch = nil }
        }
        return opened
    }

    func cancelPendingAnkiSwitch() {
        if !suspendedForBackground { ankiSwitch = nil }
    }

    private var canKeepPausedFrame: Bool {
        guard let view = player.drawable as? UIView, view.window != nil, !view.bounds.isEmpty,
              !view.subviews.isEmpty, attachedSurfaceID == videoSurfaceID else { return false }
        return !wantsPlayback && !isOpening && hasStarted && !awaitingPlaybackStart && !restartAfterStop
            && !needsFreshPlaybackAfterRecovery && pendingSeek == nil && resumeTime == nil
            && player.state == .paused && player.hasVideoOut && !externalUnavailable
    }

    func suspendForBackground(at now: ContinuousClock.Instant = .now) {
        guard let movie, !suspendedForBackground else { return }
        SupportLog.record(.videoSuspended)
        videoStudy.episodes.suspend("background")
        videoStudy.finish(reset: false)
        chosenAudioTrack = studyAudioTrack
        suspendedForBackground = true
        sliderEditingChanged(false)
        timer?.invalidate(); timer = nil
        pictureDetection.cancel()
        if let request = ankiSwitch, now < request.requested + .seconds(5), canKeepPausedFrame, let store {
            // VLC is already paused. Keep its drawable, clock and lookup untouched. A second
            // pause would invalidate the popup's original permission to resume on dismissal.
            releaseAudioSession()
            saveProgress(force: true)
            ankiSwitch?.savedPosition = store.state(for: movie).position
            logStatus("playback.anki_paused")
            return
        }
        // iPadOS can discard the renderer while locked. Ordinary background transitions
        // still stop the decoder before suspension and restore a fresh paused preview.
        ankiSwitch = nil
        previousSubtitleTarget = nil
        pause()
        openingTask?.cancel(); openingTask = nil
        subtitleLoading?.cancel(); subtitleLoading = nil
        player.stop()
        logStatus("playback.background_suspended")
    }
    func restoreAfterBackground(at now: ContinuousClock.Instant = .now) {
        guard suspendedForBackground else {
            // A system prompt can briefly reactivate the scene before the URL opens.
            if ankiSwitch?.launching == false { ankiSwitch = nil }
            return
        }
        let request = ankiSwitch
        ankiSwitch = nil
        guard let movie, let store else { return }
        SupportLog.record(.videoResumed)
        // Anki may return by callback or by hand. Only reuse a healthy, unchanged player.
        if let request, let saved = request.savedPosition, now < request.requested + .seconds(120),
           playbackAccount == (store.progressSync.config?.account ?? store.progressJournal.owners[movie.id]),
           store.state(for: movie).position == saved, canKeepPausedFrame {
            suspendedForBackground = false
            wakeOutput = VideoWakeOutput(canRetry: true)
            resumeEpisode()
            startPolling()
            logStatus("playback.anki_returned")
            return
        }
        let position = time, ended = reachedEnd
        // open() retires the old player, retaining external access until its async stop finishes.
        // A new UIView prevents a renderer from the old session covering the recovered picture.
        videoSurfaceID = UUID()
        open(store.movies.first(where: { $0.id == movie.id }) ?? movie,
             store: store, autoplay: false, position: position)
        wakeOutput = VideoWakeOutput(canRetry: true)
        needsFreshPlaybackAfterRecovery = true; reachedEnd = ended
        logStatus("playback.foreground_restored")
    }
    // Play, seek and opening all rearm the fast clock synchronously. A paused
    // player still checks for a removed drive or stopped decoder once a second.
    private func startPolling(quiet: Bool = false) {
        if !quiet { quietTicks = 0 }
        let interval = quiet ? 1.0 : 0.1
        guard pollingInterval != interval else { return }
        timer?.invalidate()
        // Common modes also keep the clock running during scrolling and live resizing.
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.tick() }
        }
        if quiet { timer.tolerance = 0.1 }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// VLC plays on through the speaker when headphones are removed, and does not resume after a call.
    private func observeAudioSession() {
        let center = NotificationCenter.default
        sessionObservers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if type == .began {
                        let resume = self.wantsPlayback
                        self.pause(); self.resumeAfterInterruption = resume
                    } else if type == .ended {
                        let resume = self.resumeAfterInterruption && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                        self.resumeAfterInterruption = false
                        if resume, self.canResumeFromPopup, !LongFormAudioCoordinator.shared.isActive { self.play() }
                    }
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                guard note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                MainActor.assumeIsolated { self?.pause() }
            }
        ]
    }
    // Pausing the movie for study is not an audio handoff. VLC queues pause on its
    // own thread. Deactivating AVAudioSession in parallel can stop its output unit
    // while the media clock continues. System pauses still relinquish it immediately.
    @ObservationIgnored private var retainedAudioForResume = false
    var canResumeFromPopup: Bool {
        guard !suspendedForBackground, !externalUnavailable,
              retainedAudioForResume || !LongFormAudioCoordinator.shared.isActive else { return false }
        // A dismissal can arrive between a decoder failure and the next quiet poll.
        return !decoderStoppedSincePause
    }
    private var decoderStoppedSincePause: Bool {
        guard hasStarted else { return false }
        let state = player.state
        return state == .stopping || state == .stopped || state == .error
    }
    // A healthy-looking paused preview can still have lost its output queues
    // while locked. Only the first Play after a wake gets a single fresh decoder.
    @ObservationIgnored private var wakeOutput: VideoWakeOutput?
    @ObservationIgnored private var outputProgress = VideoOutputProgress()
    @ObservationIgnored private var outputClock = VideoOutputClock()
    @ObservationIgnored private var resumeRequest: VideoResumeRequest?
    @ObservationIgnored private var firstAudioWithoutPicture: TimeInterval?
    @ObservationIgnored private var softwareDecodeForMovie: String?

    private func releaseAudioSession() {
        retainedAudioForResume = false
        LongFormAudioCoordinator.shared.end(owner: audioOwner)
        LongFormAudioCoordinator.deactivateAudioIfInactive()
    }

    /// A stopped decoder isn't necessarily at EOF. A pause, interrupted seek or
    /// explicit failure must keep the last selected place, even near the end.
    private var atNaturalEnd: Bool {
        guard hasStarted, wantsPlayback, pendingSeek == nil, resumeTime == nil else { return false }
        return VideoOutputProgress.isAtEnd(time: time, duration: duration)
    }

    private func finishStoppedPlayback() {
        if needsFreshPlaybackAfterRecovery {
            // A restored preview can stop by itself, including at the last frame.
            finishPlayback(failed: !hasStarted)
            return
        }
        reachedEnd = atNaturalEnd
        if reachedEnd, duration > 0 {
            time = duration
            videoStudy.episodes.finish(.completed, position: time)
        }
        let interrupted = hasStarted && !reachedEnd
        let wasPlaying = wantsPlayback
        if interrupted { needsFreshPlaybackAfterRecovery = true }
        finishPlayback(failed: !hasStarted || (interrupted && wasPlaying))
        if interrupted && wasPlaying {
            error = "Playback stopped early. Press Play to continue from here."
        }
    }

    private func finishPlayback(failed: Bool) {
        // A popup or delayed audio activation cannot grant permission to
        // restart a stopped decoder. Only a new Play can do that.
        pauseRevision &+= 1
        resumeAfterInterruption = false
        if failed, hasStarted || time > 0 { needsFreshPlaybackAfterRecovery = true }
        resumeRequest = nil
        pausedPreview = VideoPausedPreview()
        // VLC may stop a restored, paused preview on its own. Studying that
        // frame is still part of the original session until Play or Close.
        if failed || !needsFreshPlaybackAfterRecovery {
            videoStudy.episodes.finish(failed ? .playbackError : .close, position: time)
        }
        videoStudy.finish()
        stopDeadline = nil; awaitingReplayAudio = false
        previousSubtitleTarget = nil
        wantsPlayback = false; awaitingPlaybackStart = false; isPlaying = false; isOpening = false
        hasStarted = false; hasVideo = false; audioSelectionApplied = false; decoderStarting = false
        pendingSeek = nil; resumeTime = nil; stoppedWhileStartingAt = nil; restartAfterStop = false
        timer?.invalidate(); timer = nil
        pictureDetection.cancel()
        releaseAudioSession()
        VideoPlayerChrome.idleDisabled(false)
        wakeOutput = nil
        if failed {
            SupportLog.record(.videoFailed)
            error = "This video could not be played. Check that the file is complete and try opening it again."
        }
        saveProgress(force: true)
    }

    private func updateVideoSize() {
        // VLC returns zero when its output is temporarily unavailable. Never fit a
        // previously decoded movie to the full viewport just because a query failed.
        let pixels = player.videoSize
        guard pixels.width.isFinite, pixels.height.isFinite, pixels.width > 0, pixels.height > 0,
              pixels != measuredVideoPixels else { return }
        // Track creation can trail the first frame. Retry until selected, then avoid
        // rebuilding VLC's track list on every playback tick for the same format.
        let track = player.videoTracks.first(where: \.isSelected)?.video
        measuredVideoPixels = track == nil ? nil : pixels
        let next = track.map {
            VideoDisplayGeometry(pixels: pixels, orientation: $0.orientation,
                                 pixelWidth: $0.sourceAspectRatio, pixelHeight: $0.sourceAspectRatioDenominator)
        } ?? VideoDisplayGeometry(pixels: pixels)
        if geometry != next {
            geometry = next
            (player.drawable as? VLCVideoContainer)?.setRendererScale(next.rendererScale)
        }
    }

    private func tick() {
        guard !suspendedForBackground, movie != nil, player.media != nil else { return }
        let state = player.state
        if state != .paused, quietTicks > 0 { startPolling() }
        if movie?.isExternal == true {
            let now = ProcessInfo.processInfo.systemUptime
            let checkFile = pollingInterval == 1 || now - lastExternalCheck >= 1
            if checkFile { lastExternalCheck = now }
            if state == .error || ((checkFile || state == .stopped) && scopedURL.map { !FileManager.default.fileExists(atPath: $0.path) } == true) {
                externalVideoBecameUnavailable(); return
            }
            // A normal end is near the known duration. An early stop is an I/O interruption;
            // do not replace the saved clock with VLC's reset-to-zero stopped clock.
            if state == .stopped, hasStarted, !awaitingPlaybackStart, !needsFreshPlaybackAfterRecovery,
               duration > 0, time < duration - 2 {
                externalVideoBecameUnavailable(); return
            }
        }
        // During teardown a stale length/clock must never consume a queued seek.
        // Some VLC players stay in .stopping even after the last frame.
        if state == .stopping {
            guard videoStudyActive else { return }
            if stopDeadline == nil { stopDeadline = .now + Self.stopLimit }
            guard let stopDeadline, ContinuousClock.now >= stopDeadline else { return }
            self.stopDeadline = nil
            if restartAfterStop, let movie, let store {
                let target = resumeTime ?? 0
                videoSurfaceID = UUID()
                open(movie, store: store, autoplay: wantsPlayback, position: target)
            } else {
                finishStoppedPlayback()
            }
            return
        }
        stopDeadline = nil
        // A seek issued while VLC was still stopping restarts the player once it has stopped.
        if restartAfterStop, state == .stopped {
            restartAfterStop = false; error = nil
            hasStarted = false; decoderStarting = false; audioSelectionApplied = false
            if wantsPlayback {
                playAfterAudioActivation()
            } else {
                player.audio?.isMuted = true
                startDecoder()
            }
            return
        }
        if state == .error {
            finishPlayback(failed: true)
            return
        }
        if state == .stopped {
            if awaitingReplayAudio { return }
            if awaitingPlaybackStart {
                guard videoStudyActive else { return }
                // VLC can race straight through an error and return to stopped between ticks.
                // Allow a transient stopped state while an asynchronous play request starts.
                let now = ProcessInfo.processInfo.systemUptime
                if let since = stoppedWhileStartingAt {
                    if now - since >= 2 { finishPlayback(failed: true) }
                } else { stoppedWhileStartingAt = now }
            } else {
                finishStoppedPlayback()
            }
            return
        }
        stoppedWhileStartingAt = nil
        if !hasStarted, state == .playing || state == .paused {
            hasStarted = true; decoderStarting = false
            if player.rate != Float(speed) { player.rate = Float(speed) }
            player.deselectAllTextTracks()
        }
        if !wantsPlayback { resumeRequest = nil }
        if videoStudyActive, var request = resumeRequest {
            let live = player.isPlaying
            switch request.observe(playing: state == .playing && live, paused: state == .paused && !live,
                                   at: ProcessInfo.processInfo.systemUptime) {
            case .confirmed:
                resumeRequest = nil
            case .waitForOutput: break
            case .retryPlay:
                resumeRequest = request
                if retainedAudioForResume {
                    // A pending seek can time out on the same tick as this retry.
                    if request.previewTarget != nil, pendingSeek != nil { observeClock() }
                    player.play()
                    if let target = resumeRequest?.previewTarget { player.time = VLCTime(int: target) }
                }
            case .stalled:
                stopStalledOutput()
                return
            }
        }
        // Observation notifies on every assignment, so only actual changes are written back.
        if state == .playing {
            if awaitingPlaybackStart, resumeRequest == nil { awaitingPlaybackStart = false }
        } else if state == .paused {
            // Respect pauses initiated by the system (for example an audio interruption),
            // while allowing an explicit play request to finish asynchronously.
            if !awaitingPlaybackStart, wantsPlayback {
                wantsPlayback = false
                releaseAudioSession()
            }
            if !wantsPlayback, awaitingPlaybackStart { awaitingPlaybackStart = false }
        }
        // A settled pause: VLC is idle, so its picture, counters, length, and clock cannot change.
        // Skipping those reads keeps the paused player (the usual dictionary lookup state) from
        // spending main-thread time and SwiftUI updates ten times a second.
        let quiet = state == .paused && !wantsPlayback && !awaitingPlaybackStart && !restartAfterStop
            && pendingSeek == nil && resumeTime == nil
        if quiet {
            // Give a late first picture a few quick ticks to report its geometry.
            if quietTicks < 4 {
                quietTicks += 1
                if quietTicks == 4 { startPolling(quiet: true) }
            }
            if isPlaying { isPlaying = false }
            if isOpening { isOpening = false }
            // VLC creates its video output only when the first picture decodes, which can trail a
            // paused restore's landed seek by a tick or two. Picture geometry, crop, and frame
            // capture depend on these, so they are still learned while quiet, then left alone.
            let videoOut = player.hasVideoOut
            if hasVideo != videoOut { hasVideo = videoOut }
            if hasVideo, measuredVideoPixels == nil { updateVideoSize() }
            if duration == 0 {
                let length = Double(player.media?.length.intValue ?? 0) / 1000
                if length > 0 { duration = length }
            }
        } else {
            // A pause during opening must remain effective when VLC finishes opening.
            if !wantsPlayback && hasStarted && player.isPlaying { player.pause() }
            let playing = wantsPlayback && player.isPlaying
            if isPlaying != playing { isPlaying = playing }
            let opening = !hasStarted && (state == .opening || (awaitingPlaybackStart && wantsPlayback))
            if isOpening != opening { isOpening = opening }
            let videoOut = player.hasVideoOut
            if hasVideo != videoOut { hasVideo = videoOut }
            if hasVideo { updateVideoSize() }
            if let counters = player.media?.statistics {
                decodedPictures = Int(clamping: counters.decodedVideo)
                displayedPictures = Int(clamping: counters.displayedPictures)
                lostPictures = Int(clamping: counters.lostPictures)
                latePictures = Int(clamping: counters.latePictures)
                decodedAudioBlocks = Int(clamping: counters.decodedAudio)
                playedAudioBuffers = Int(clamping: counters.playedAudioBuffers)
            }
            let length = Double(player.media?.length.intValue ?? 0) / 1000
            if length > 0, duration != length { duration = length }
        }
        // A file whose length VLC never reports still gets its queued seek after a grace period.
        if let resume = resumeTime, hasStarted, !restartAfterStop {
            let graceElapsed = videoStudyActive && ProcessInfo.processInfo.systemUptime - resumeQueuedAt > 3
            if player.isSeekable, duration > 0 || graceElapsed {
                resumeTime = nil
                beginSeek(resume)
            } else if graceElapsed {
                resumeTime = nil
                previousSubtitleTarget = nil
                if let clock = PlaybackSeek.validatedClock(Double(player.time.intValue) / 1000, duration: duration) {
                    time = clock
                }
                error = "This video does not support seeking. Playback will continue from its current position."
            }
        }
        var outputHeld = false
        let running = hasStarted && isPlaying && state == .playing && pendingSeek == nil && resumeTime == nil
            && (duration == 0 || time < duration - 0.5)
        if var wake = wakeOutput {
            // Lost hardware output can clear hasVideo itself. Use the selected
            // track to distinguish that case from an actual audio-only file.
            switch wake.sample(monitoring: running && videoStudyActive && resumeRequest == nil,
                               frames: displayedPictures, buffers: playedAudioBuffers, position: time,
                               at: ProcessInfo.processInfo.systemUptime, frameRate: wakeFrameRate,
                               silent: player.audioTracks.isEmpty) {
            case .waiting: wakeOutput = wake
            case .unmonitored: wakeOutput = nil
            case .recovered:
                wakeOutput = nil
                SupportLog.record(.videoRecovered)
            case .stalled(let position):
                time = position
                stopStalledOutput()
                return
            }
        }
        // The clock matters only while playing or landing a seek; a settled pause never adopts it.
        if !quiet {
            if videoStudyActive, waitingForFirstPicture() { return }
            if running, hasVideo {
                let now = ProcessInfo.processInfo.systemUptime
                switch outputProgress.sample(frames: displayedPictures, buffers: playedAudioBuffers, at: now) {
                case .advance: observeClock(outputAt: now)
                case .hold:
                    outputClock.interrupt()
                    outputHeld = true
                case .stalled:
                    stopStalledOutput()
                    return
                }
            } else {
                outputProgress = VideoOutputProgress()
                observeClock()
            }
        }
        if !audioSelectionApplied, let movie, let store {
            let tracks = player.audioTracks
            if !tracks.isEmpty {
                let saved = store.state(for: movie).audioTrack.value
                let preferred = VideoAudioChoice.preferredIndex(saved: saved, languages: tracks.map(\.language))
                if let index = preferred ?? tracks.firstIndex(where: { $0.isSelected }) {
                    chosenAudioTrack = VideoSentenceTrack(tracks: tracks, index: index)
                    if !tracks[index].isSelected { player.selectTrack(at: index, type: .audio) }
                    audioSelectionApplied = true
                    audioTrackRevision &+= 1
                }
            }
        }
        VideoPlayerChrome.idleDisabled(wantsPlayback && (isPlaying || isOpening))
        if abs(time - lastSavedTime) >= Self.periodicSaveInterval { saveProgress() }
        let signature = "\(state.rawValue)|\(isPlaying)|\(isOpening)|\(hasVideo)|\(videoSize)"
        let now = ProcessInfo.processInfo.systemUptime
        if trackingVideoStudy && hasStarted {
            let watching = !outputHeld && isPlaying && state == .playing && pendingSeek == nil && resumeTime == nil
            videoStudy.sample(playing: watching, cues: displayedCues, time: SubtitleTrack.subtitleTime(at: time, delay: delay),
                              waiting: wantsPlayback && !watching, now: now)
            sampleEpisode(playing: watching)
        }
        if signature != lastDiagnosticState {
            lastDiagnosticState = signature; lastDiagnosticTick = now
            logStatus("playback.state_changed")
        } else if !quiet, now - lastDiagnosticTick >= 5 {
            lastDiagnosticTick = now; logStatus("playback.heartbeat")
        }
    }
    // The MP4 demuxer can jump the clock or stall at successive AVFoundation edits.
    // Detect cuts that require special edit-list handling before choosing a reader.
    nonisolated enum MovieReader: Sendable { case standard, audioVideo, edited, trimmed, welcome }
    // Resolve the bundle identity once on the reader worker. The library copy may be
    // renamed, and a user's own video with the same title must keep its usual reader.
    private nonisolated static let welcomeMovieID = BundledMedia.samples.video?.first.flatMap {
        try? ContentHash.movie(at: $0)
    }

    @concurrent static func movieReader(_ url: URL, id: String? = nil) async -> MovieReader {
        // VLC's default MP4 demuxer can freeze this clip after stepping several
        // subtitles while paused. Its avformat reader handles these seeks correctly.
        if let id, id == welcomeMovieID { return .welcome }
        guard ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) else { return .standard }
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), !Task.isCancelled else { return .standard }
        for track in tracks {
            guard let segments = try? await track.load(.segments),
                  segments.lazy.filter({ !$0.isEmpty }).prefix(2).count > 1 else { continue }
            // A cut between keyframes can expose negative timestamps to VLCKit's
            // timer. Use simple edit processing when decoding requires preroll.
            return await hasPreroll(asset, track) ? .trimmed : .edited
        }
        // The native MP4 reader can lose the A/V clock after a long study
        // pause and seek, then report zero and stall both queues on Play.
        // Route ordinary audio-backed MP4/MOV files through the same reader
        // as the intro. Keep the native reader for silent frame stepping.
        if !tracks.isEmpty, let audio = try? await asset.loadTracks(withMediaType: .audio), !audio.isEmpty {
            return .audioVideo
        }
        return .standard
    }

    @concurrent private static func hasPreroll(_ asset: AVURLAsset, _ track: AVAssetTrack) async -> Bool {
        guard let reader = try? AVAssetReader(asset: asset) else { return true }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return true }
        defer { reader.cancelReading() }
        // Skip empty edit markers. Inspect only the first compressed picture.
        func preroll(_ sample: CMSampleBuffer) -> Bool? {
            guard CMSampleBufferGetTotalSampleSize(sample) > 0 else { return nil }
            let flags = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
            return flags?.first?[kCMSampleAttachmentKey_DoNotDisplay as String] as? Bool == true
                || CMSampleBufferGetPresentationTimeStamp(sample).seconds < 0
        }
        if #available(iOS 26.0, *) {
            let provider = reader.outputProvider(for: output)
            do {
                try reader.start()
                for _ in 0..<8 {
                    guard let sample = try await provider.next() else { break }
                    if let value = sample.withUnsafeSampleBuffer({ preroll($0) }) { return value }
                }
            } catch { return true }
        } else {
            reader.add(output)
            guard reader.startReading() else { return true }
            for _ in 0..<8 {
                guard let sample = output.copyNextSampleBuffer() else { break }
                if let value = preroll(sample) { return value }
            }
        }
        return true
    }
    /// Matroska often omits the AVC profile. On devices that accept High 10
    /// but fail every frame, VLC can play audio all the way to EOF with no
    /// picture. Retry only that file, keeping hardware for ordinary movies.
    private func waitingForFirstPicture() -> Bool {
        guard displayedPictures == 0, playedAudioBuffers > 0, isPlaying,
              pendingSeek == nil, resumeTime == nil, let movie, let store,
              player.media?.videoTracks.contains(where: { $0.codec == 0x34363268 }) == true else {
            firstAudioWithoutPicture = nil
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        if firstAudioWithoutPicture == nil { firstAudioWithoutPicture = now }
        guard now - (firstAudioWithoutPicture ?? now) > 1.5 else { return true }
        if softwareDecodeForMovie == movie.id {
            pause()
            SupportLog.record(.videoFailed)
            error = "No picture could be decoded from this video."
        } else {
            logStatus("playback.retry_software_video", level: "warning")
            softwareDecodeForMovie = movie.id
            // No frame has been presented. The existing view can host the new decoder.
            open(movie, store: store, autoplay: true, position: time)
        }
        return true
    }

    private var wakeFrameRate: Double {
        guard let track = player.videoTracks.first(where: \.isSelected)?.video,
              track.frameRateDenominator > 0 else { return 0 }
        return Double(track.frameRate) / Double(track.frameRateDenominator) * min(speed, 1)
    }

    private func stopStalledOutput() {
        guard wantsPlayback, videoStudyActive, !suspendedForBackground, let movie else { return }
        SupportLog.record(.videoStalled)
        logStatus("playback.output_stalled", level: "warning")
        if wakeOutput?.canRetry == true, !externalUnavailable, !reachedEnd, let store,
           playbackAccount == (store.progressSync.config?.account ?? store.progressJournal.owners[movie.id]),
           let current = store.movies.first(where: { $0.id == movie.id }) {
            // Keep the last requested position, including a seek still awaiting
            // acknowledgement. Retire the locked surface along with its player.
            videoSurfaceID = UUID()
            open(current, store: store, autoplay: true, position: time)
            wakeOutput = VideoWakeOutput(canRetry: false)
            return
        }
        // Retire the clock as well as the picture. A late seek timeout must
        // never replace the viewer's last target while waiting for Play.
        player.stop()
        finishPlayback(failed: true)
        needsFreshPlaybackAfterRecovery = true
        error = "Video playback stopped responding. Press Play to retry from here."
    }

    private func observeClock(outputAt now: TimeInterval? = nil) {
        // A nearby previous frame may be within the landing tolerance, but
        // it cannot acknowledge a command that hasn't been sent yet.
        guard !pausedPreview.awaitingDispatch else { return }
        let clock = Double(player.time.intValue) / 1000
        let observedClock = PlaybackSeek.validatedClock(clock, duration: duration)
        if let seek = pendingSeek {
            let now = ProcessInfo.processInfo.systemUptime
            switch seek.sample(observedClock ?? .nan, at: now) {
            case .waiting: break
            case .landed(let position): pendingSeek = nil; acceptPlaybackClock(position); logStatus("playback.seek_landed")
            case .timedOut:
                logStatus("playback.seek_timeout", level: "warning")
                pausedPreview.discardSeek(&resumeRequest)
                pendingSeek = nil
                previousSubtitleTarget = nil
                skippedIntro = nil
                if let observedClock { time = observedClock }
                error = "VLC could not reach the requested position. Try seeking again."
            }
        } else if resumeTime == nil, hasStarted, !awaitingPlaybackStart, isPlaying, let observedClock {
            // VLCKit's interpolated time can keep advancing after a paused seek. The
            // decoder is still paused: adopting that clock scrolls subtitles and saves
            // unwatched progress. Only playing output or an explicit seek may move time.
            acceptPlaybackClock(outputClock.position(observedClock, after: time, rate: speed, duration: duration,
                                                      frames: displayedPictures, buffers: playedAudioBuffers, at: now))
        }
    }
    private func acceptPlaybackClock(_ position: Double) {
        time = position
        if let target = previousSubtitleTarget, position >= target { previousSubtitleTarget = nil }
    }
    /// Correlates intent, actual VLC output, and the native drawable with presentation events.
    /// No media names, paths, subtitles, or application secrets enter the record.
    func logStatus(_ event: StaticString, level: StaticString = "info") {
        var fields: [String: DiagnosticValue] = [
            "session": .id(sessionID.uuidString), "movie_present": .flag(movie != nil),
            "intent_play": .flag(wantsPlayback), "playing": .flag(isPlaying), "opening": .flag(isOpening),
            "has_video": .flag(hasVideo), "time": .number(time), "duration": .number(duration),
            "speed": .number(speed), "delay": .number(delay), "pending_seek": .flag(pendingSeek != nil || resumeTime != nil),
            "video_width": .number(videoSize.width), "video_height": .number(videoSize.height),
            "decoded_frames": .count(decodedPictures), "submitted_frames": .count(displayedPictures),
            "lost_frames": .count(lostPictures), "late_frames": .count(latePictures),
            "decoded_audio": .count(decodedAudioBlocks), "played_audio": .count(playedAudioBuffers),
            "subtitle_cues": .count(track?.cues.count ?? 0), "active_cues": .count(activeCues.count)]
        if let movie { fields["movie"] = .id(movie.id); fields["external"] = .flag(movie.isExternal) }
        if let player = storedPlayer {
            fields["vlc_state"] = .count(player.state.rawValue)
            fields["decoder_playing"] = .flag(player.isPlaying)
            fields["audio_muted"] = .flag(player.audio?.isMuted ?? false)
            fields["audio_tracks"] = .count(player.audioTracks.count)
            if let view = player.drawable as? UIView {
                fields["drawable_in_window"] = .flag(view.window != nil)
                fields["drawable_hidden"] = .flag(view.isHidden)
                fields["drawable_width"] = .number(view.bounds.width)
                fields["drawable_height"] = .number(view.bounds.height)
                fields["drawable_children"] = .count(view.subviews.count)
            }
        }
        Diagnostics.record(event, fields, level: level)
    }
    func toggle() { if wantsPlayback { pauseForStudy(source: "transport") } else { play() } }
    #if SEIUN_MAC_BUILD
    /// Saved Study can keep a replay paused while the movie window is inactive.
    /// Reusing that VLC queue on return can stop both audio and video after one
    /// frame. Prime the next explicit Play at the held time, like a paused seek.
    /// Do not touch the displayed frame or replace a pending user seek.
    func pauseSavedLesson() {
        guard wantsPlayback else { return }
        pauseForStudy(source: "savedLesson")
        guard retainedAudioForResume, hasVideo, settledSeekRevision != nil,
              player.isSeekable, !player.audioTracks.isEmpty else { return }
        pausedPreview.holdForPlayback(at: PlaybackSeek.milliseconds(time))
        MacStudyLog.action("saved.lesson.pause")
    }
    #endif

    func pauseForStudy(source: String = "study") {
        // Opening a panel during an interruption cancels automatic resumption
        // without queuing another VLC pause on an already paused movie.
        resumeAfterInterruption = false
        if wantsPlayback { pause(keepSession: true, source: source) }
    }
    func play() {
        logStatus("playback.play_pressed")
        outputClock.interrupt()
        outputProgress = VideoOutputProgress()
        guard !suspendedForBackground else { return }
        ankiSwitch = nil
        noteVideoStudyActivity()
        if !wantsPlayback {
            SupportLog.record(.videoPlayed)
            recordVideoEvent(.playRequest)
        }
        // Play can arrive before the next poll observes a terminal state.
        // Leave an explicit seek queued during teardown in charge of its restart.
        let state = player.state
        let interrupted = hasStarted && !restartAfterStop && !externalUnavailable &&
            (state == .error || ((state == .stopping || state == .stopped) && !atNaturalEnd))
        // A foreground restore already created a fresh player and surface. Promote
        // its pending open or resume its paused picture through normal audio activation.
        // A stopped decoder, missing output or replay from EOF still needs a fresh open.
        if needsFreshPlaybackAfterRecovery, !reachedEnd, !externalUnavailable, !interrupted,
           !restartAfterStop, state != .error, state != .stopping,
           isOpening || decoderStarting || (hasStarted && state == .paused && player.hasVideoOut) {
            needsFreshPlaybackAfterRecovery = false
        }
        if needsFreshPlaybackAfterRecovery || interrupted, let movie, let store {
            let position = reachedEnd ? 0 : time
            videoSurfaceID = UUID()
            open(store.movies.first(where: { $0.id == movie.id }) ?? movie,
                 store: store, autoplay: true, position: position)
            logStatus("playback.recovery_play_started")
            return
        }
        if isOpening && player.media == nil {
            guard !wantsPlayback else { return }
            LongFormAudioCoordinator.shared.begin(owner: audioOwner) { [weak self] in self?.pause() }
            wantsPlayback = true
            return
        }
        if externalUnavailable || player.media == nil, let movie, let store {
            open(store.movies.first(where: { $0.id == movie.id }) ?? movie, store: store)
            return
        }
        guard movie != nil, player.media != nil else { return }
        reachedEnd = false
        startPolling()
        pendingSeek?.includePlaybackRate(speed)
        if player.state == .stopping {
            // VLC ignores play while tearing the session down; restart once it has stopped.
            wantsPlayback = true; awaitingPlaybackStart = true; restartAfterStop = true
            if resumeTime == nil { time = 0 }
            return
        }
        if player.state == .stopped || player.state == .error {
            // A seek queued from the end keeps its target; otherwise restart from the beginning.
            if resumeTime == nil { time = 0 }
            hasStarted = false
            pendingSeek = nil; restartAfterStop = false
            awaitingPlaybackStart = true; audioSelectionApplied = false
            error = nil
        }
        resumeRequest = hasStarted ? VideoResumeRequest(started: ProcessInfo.processInfo.systemUptime,
                                                       studyPause: retainedAudioForResume) : nil
        if retainedAudioForResume, hasStarted, !restartAfterStop {
            if !VideoDefaults.isTestRun, player.audio?.isMuted == true { player.audio?.isMuted = false }
            // The same movie still owns the active session. Switching player, interruption,
            // route loss, background, or closing the movie clears this fast path.
            wantsPlayback = true; awaitingPlaybackStart = true
            VideoPlayerChrome.idleDisabled(true)
            startDecoder()
            return
        }
        retainedAudioForResume = false
        // A real handoff needs to reclaim the movie audio session.
        wantsPlayback = true; awaitingPlaybackStart = true
        VideoPlayerChrome.idleDisabled(true)
        playAfterAudioActivation()
    }
    private func playAfterAudioActivation() {
        awaitingReplayAudio = !hasStarted && !decoderStarting
        stoppedWhileStartingAt = nil
        activateAudioSessionInBackground { [weak self] in
            guard let self else { return }
            self.awaitingReplayAudio = false
            guard self.wantsPlayback, !self.suspendedForBackground, !self.decoderStoppedSincePause else { return }
            self.startDecoder()
        }
    }
    private func startDecoder() {
        // Seeking from EOF already queued Play to obtain a preview. Another
        // Play before VLC reports startup must not start a second decoder.
        guard !decoderStarting else { return }
        if !hasStarted { decoderStarting = true }
        player.play()
        // VLC's VideoToolbox queue can fill while previewing a paused
        // seek. Start the playing timeline at that selection so VLC
        // discards the paused queue before decoding the next frames.
        resumeRequest?.playSentAt = ProcessInfo.processInfo.systemUptime
        if let target = pausedPreview.takeForPlay(), hasStarted, wantsPlayback, resumeTime == nil {
            resumeRequest?.previewTarget = target
            player.time = VLCTime(int: target)
        }
    }
    func pause() { pause(keepSession: false, source: "system") }
    private func pause(keepSession: Bool, source: String) {
        outputClock.interrupt()
        pausedPreview.interruptPlay(&resumeRequest, stillPaused: player.state == .paused && !player.isPlaying)
        firstAudioWithoutPicture = nil
        // Route loss and interruptions matter even when the decoder is already paused.
        pauseRevision &+= 1
        if wantsPlayback { SupportLog.record(.videoPaused) }
        logStatus("playback.pause_requested")
        if wantsPlayback && hasStarted && source != "statistics" {
            recordVideoEvent(.pauseRequest, source: source)
        }
        let keep = keepSession && wantsPlayback && hasStarted && !suspendedForBackground
            && (isPlaying || retainedAudioForResume) && !restartAfterStop
        wantsPlayback = false; resumeAfterInterruption = false
        if awaitingReplayAudio {
            // Pause invalidated the pending activation. VLC was never asked to
            // start, so its stopped state is expected and must not time out.
            awaitingReplayAudio = false; awaitingPlaybackStart = false
            stoppedWhileStartingAt = nil
            timer?.invalidate(); timer = nil
        } else if decoderStarting {
            // VLC can accept Pause during opening before it has a picture.
            // Silence it immediately and keep polling. The same path that
            // displays a paused seek will pause it as soon as it starts.
            player.audio?.isMuted = true
        } else {
            player.pause()
        }
        isPlaying = false
        if trackingVideoStudy && hasStarted {
            videoStudy.sample(playing: false, cues: [], time: SubtitleTrack.subtitleTime(at: time, delay: delay))
            sampleEpisode(playing: false)
        }
        if keep { retainedAudioForResume = true }
        else { releaseAudioSession() }
        saveProgress(force: true); VideoPlayerChrome.idleDisabled(false)
    }

    struct IntroOffer: Equatable {
        let revision: Int
        let session: UUID
        let track: String
        let target: Double
    }

    private var skippedIntro: IntroOffer?
    var introOffer: IntroOffer? {
        guard let track, let intro = track.intro, !isOpening, hasVideo, !externalUnavailable,
              !suspendedForBackground, error == nil, let revision = settledSeekRevision,
              let target = intro.target(at: time, delay: delay, duration: duration),
              storedPlayer?.isSeekable == true else { return nil }
        let offer = IntroOffer(revision: revision, session: sessionID, track: track.fingerprint, target: target)
        // A playing seek may settle just before the requested frame. Do not
        // flash the button back on until a different seek re-enters the intro.
        return offer == skippedIntro ? nil : offer
    }

    /// Revalidate at tap time. A retiring button must never seek a replacement
    /// episode or use an offset from before a subtitle timing adjustment.
    func skipIntro(_ offer: IntroOffer) {
        guard offer == introOffer, let state = storedPlayer?.state,
              state != .error, state != .stopped, state != .stopping else { return }
        // The last sampled playback clock may be a tick behind the decoder.
        // A tap during the exit animation must never seek backwards.
        if isPlaying, Double(player.time.intValue) / 1000 >= offer.target { return }
        recordVideoEvent(.gesture, source: "skipIntro", value: offer.target)
        seek(offer.target)
        skippedIntro = IntroOffer(revision: seekRevision, session: offer.session, track: offer.track, target: offer.target)
    }

    func seek(_ seconds: Double) {
        previousSubtitleTarget = nil
        Diagnostics.record("playback.seek_requested", ["session": .id(sessionID.uuidString), "from": .number(time), "target": .number(seconds)])
        guard !externalUnavailable else { error = ExternalVideoAccess.reconnectMessage; return }
        guard movie != nil, !suspendedForBackground else { return }
        SupportLog.record(.videoSeeked)
        ankiSwitch = nil
        seekRevision &+= 1
        pausedPreview.discardSeek(&resumeRequest) // A newer seek supersedes both preview paths.
        defer { if !wantsPlayback { saveProgress(force: true) } }
        // Before VLC reports a length the target cannot be clamped; it is applied once it can.
        let target = duration > 0 ? PlaybackSeek.clamp(seconds, duration: duration) : max(0, seconds.isFinite ? seconds : 0)
        recordVideoEvent(.seek, source: target < time ? "backward" : "forward", value: target)
        reachedEnd = false
        if target < time {
            videoStudy.resetPass()
            videoStudy.episodes.resetCues()
        }
        if player.media == nil {
            if isOpening { time = target }
            return
        }
        // A seek after a terminal failure requests a paused picture. Start
        // it on the replacement, so an immediate Play promotes the same open
        // instead of racing two decoders for the picture and audio session.
        if needsFreshPlaybackAfterRecovery, timer == nil, !isOpening, let movie, let store {
            time = target
            saveProgress(force: true)
            videoSurfaceID = UUID()
            open(store.movies.first(where: { $0.id == movie.id }) ?? movie,
                 store: store, autoplay: false, position: target)
            return
        }
        startPolling()
        if player.state == .stopping {
            // VLC is tearing the session down; park the target and restart once it has stopped.
            // Like a seek from the stopped state, the restart shows the frame paused.
            time = target; resumeTime = target; pendingSeek = nil; resumeQueuedAt = ProcessInfo.processInfo.systemUptime
            awaitingPlaybackStart = true; restartAfterStop = true; wantsPlayback = false
            releaseAudioSession()
        } else if player.state != .stopped, player.state != .error, player.isSeekable, duration > 0 {
            resumeTime = nil; beginSeek(target)
        } else {
            // Queue scrubs made during opening or after reaching the end.
            time = target; resumeTime = target; pendingSeek = nil; resumeQueuedAt = ProcessInfo.processInfo.systemUptime
            if player.state == .stopped || player.state == .error {
                awaitingPlaybackStart = true; restartAfterStop = false; awaitingReplayAudio = false
                error = nil
                hasStarted = false; audioSelectionApplied = false
                if !wantsPlayback { player.audio?.isMuted = true }
                startDecoder()
            }
        }
    }
    private func beginSeek(_ seconds: Double) {
        outputClock = VideoOutputClock()
        outputProgress = VideoOutputProgress()
        let maxSeekSeconds = Double(Int32.max - 1) / 1000
        let rawTarget = duration > 0 ? PlaybackSeek.clamp(seconds, duration: duration) : max(0, seconds.isFinite ? seconds : 0)
        let target = min(maxSeekSeconds, rawTarget)
        time = target
        pendingSeek = PlaybackSeek(target: target, startedAt: ProcessInfo.processInfo.systemUptime,
                                   sourceClock: Double(player.time.intValue) / 1000,
                                   playbackRate: wantsPlayback ? speed : 0)
        let position = PlaybackSeek.milliseconds(target)
        pausedPreview.seek(to: position, wantsPlayback: wantsPlayback, resume: resumeRequest,
                           hasAudio: !player.audioTracks.isEmpty, paused: !wantsPlayback && player.state == .paused)
        if pausedPreview.awaitingDispatch {
            // VLCKit ignores clock updates while a seek is in progress. Several
            // synchronous previews can leave its paused clock at the first one.
            // Keep the UI responsive above and submit only the last request in
            // this turn. Play consumes that same target in startDecoder().
            let revision = seekRevision, session = sessionID
            Task { @MainActor [weak self] in
                guard let self, self.sessionID == session, self.seekRevision == revision,
                      !self.suspendedForBackground, !self.externalUnavailable,
                      let preview = self.pausedPreview.takeForPreview() else { return }
                self.player.time = VLCTime(int: preview)
            }
            return
        }
        player.time = VLCTime(int: position)
        // Without an audio clock, VLC can leave the old picture displayed
        // after a paused seek. Stepping an audio-backed movie would instead
        // disrupt synchronization when resuming, especially at non-unit rates.
        if !wantsPlayback, player.state == .paused, player.audioTracks.isEmpty {
            player.gotoNextFrame()
        }
    }
    func adjacentCue(_ direction: Int) {
        guard let track, !suspendedForBackground, !externalUnavailable else { return }
        // Navigate the actual cue boundaries. Fixed time offsets skip short
        // dialogue, especially when a second tap follows a paused seek.
        let cursor = max(time, previousSubtitleTarget ?? time)
        let current = SubtitleTrack.subtitleTime(at: cursor, delay: delay)
        let cue = direction > 0 ? track.cues.first { $0.start > current }
                                : track.previousPlaybackCue(at: cursor, delay: delay)
        if let cue {
            recordVideoEvent(.subtitleJump, cue: cue, source: direction > 0 ? "next" : "previous")
            seek(cue.start + delay)
            previousSubtitleTarget = time
        }
    }
    func playPreviousSubtitle() {
        guard !suspendedForBackground, !externalUnavailable,
              let cue = track?.previousPlaybackCue(at: max(time, previousSubtitleTarget ?? time), delay: delay) else { return }
        recordVideoEvent(.subtitleJump, cue: cue, source: "keyboardPrevious")
        playSubtitle(cue)
    }
    /// Subtitle-targeted actions share the same seek/play order and early-landing cursor.
    func playSubtitle(_ cue: SubtitleCue) {
        guard !suspendedForBackground, !externalUnavailable else { return }
        seek(cue.start + delay)
        // Live replay is already playing (or waiting for its original Play).
        // Starting a second audio activation could replay a newer seek twice.
        if !wantsPlayback { play() }
        previousSubtitleTarget = time
    }
    func setDelay(_ value: Double) {
        previousSubtitleTarget = nil
        delay = min(600, max(-600, value))
        recordVideoEvent(.delay, value: delay)
        guard let movie, let store else { return }
        store.update(movie.id) { $0.delay = store.stamp(delay) }
    }
    func setSpeed(_ value: Double) {
        outputClock.interrupt()
        Diagnostics.record("playback.speed_changed", ["speed": .number(value)])
        speed = value; player.rate = Float(value)
        recordVideoEvent(.speed, value: speed)
        if wantsPlayback { pendingSeek?.includePlaybackRate(value) }
        guard let movie, let store else { return }
        store.update(movie.id) { $0.speed = store.stamp(value) }
    }
    private enum AppearanceSetting { case fontSize, subtitleInset, subtitleOpacity, furigana, zoom }
    @ObservationIgnored private var previewedSettings: Set<AppearanceSetting>?

    // Refresh the preview at finger speed, but write the library and notify
    // sync only once per drag. Discrete changes (including VoiceOver) save immediately.
    func sliderEditingChanged(_ editing: Bool) {
        if editing {
            if previewedSettings == nil { previewedSettings = [] }
        } else if let settings = previewedSettings {
            previewedSettings = nil
            saveAppearanceSettings(settings)
        }
    }

    private func sliderChanged(_ setting: AppearanceSetting) {
        if previewedSettings != nil { previewedSettings?.insert(setting) }
        else { saveAppearanceSettings([setting]) }
    }

    private func saveAppearanceSettings(_ settings: Set<AppearanceSetting>) {
        guard !settings.isEmpty, let movie, let store else { return }
        if settings.contains(.furigana) { recordVideoEvent(.furigana, value: showFurigana ? 1 : 0) }
        if settings.contains(.fontSize) { recordVideoEvent(.subtitleSize, value: Double(fontSize)) }
        if settings.contains(.subtitleInset) { recordVideoEvent(.subtitleInset, value: Double(subtitleInset)) }
        if settings.contains(.subtitleOpacity) { recordVideoEvent(.subtitleOpacity, value: subtitleOpacity) }
        if settings.contains(.zoom) { recordVideoEvent(.zoom, value: zoom) }
        store.update(movie.id) { state in
            for setting in settings {
                switch setting {
                case .fontSize: state.fontSize = store.stamp(fontSize)
                case .furigana: state.furigana = store.stamp(showFurigana)
                case .subtitleInset:
                    // A factory inset adapts to the iPad landscape viewport. Reuse
                    // its unstamped local value to distinguish a manual 4 pt choice.
                    state.subtitleInset = subtitleInsetAdjusted ? store.stamp(subtitleInset) : Versioned(MovieState.defaultSubtitleInset)
                case .subtitleOpacity: state.subtitleOpacity = store.stamp(subtitleOpacity)
                case .zoom: state.zoom = store.stamp(zoom)
                }
            }
        }
    }

    func setFontSize(_ value: Double) {
        fontSize = VideoSubtitleSize.displayed(value)
        sliderChanged(.fontSize)
    }
    func setFurigana(_ value: Bool) {
        showFurigana = value
        saveAppearanceSettings([.furigana])
    }
    func resetSubtitleAppearance() {
        let settings: Set<AppearanceSetting> = [.fontSize, .subtitleInset, .subtitleOpacity, .furigana]
        previewedSettings?.subtract(settings)
        fontSize = 28
        subtitleInset = MovieState.defaultSubtitleInset
        subtitleInsetAdjusted = false
        subtitleOpacity = 0.58
        showFurigana = true
        saveAppearanceSettings(settings)
    }
    func setSubtitleInset(_ value: Double) {
        subtitleInsetAdjusted = true
        subtitleInset = min(160, max(0, value))
        sliderChanged(.subtitleInset)
    }
    func setSubtitleOpacity(_ value: Double) {
        subtitleOpacity = min(1, max(0, value.isFinite ? value : 0.58))
        sliderChanged(.subtitleOpacity)
    }
    func setKeepLastSubtitle(_ value: Bool) {
        recordVideoEvent(.keepLast, value: value ? 1 : 0)
        keepLastSubtitle = value
        VideoDefaults.keepLastSubtitle = value
    }
    /// An automatic result is stamped so that a person's choice on any device outranks it.
    func setCrop(_ value: PictureCrop, automatic: Bool = false) {
        if !automatic { recordVideoEvent(.crop, value: value.width * value.height) }
        // Any choice, the user's or a finished first-play scan, ends a scan still sampling.
        pictureDetection.cancel()
        pictureStatus = nil
        pictureNotice = nil
        crop = value
        guard let movie, let store else { return }
        store.update(movie.id) { $0.crop = automatic ? store.stampAutomatic(value) : store.stamp(value) }
    }
    func setZoom(_ value: Double) {
        zoom = min(1.5, max(1, value.isFinite ? value : 1))
        sliderChanged(.zoom)
    }
    /// Scan the frame VLC is showing right now for encoded black borders and crop to the picture.
    @discardableResult
    func detectPictureCrop() -> Task<Void, Never>? {
        guard movie != nil, hasVideo else { pictureStatus = "Start the video first, then detect."; return nil }
        // Register synchronously so the next preset, scan or teardown cancels this
        // request even if VLC hasn't started writing its snapshot yet.
        let session = sessionID
        return pictureDetection.start { [weak self] in
            guard let self, !Task.isCancelled, self.sessionID == session else { return }
            let scan = await self.scanCurrentFrame()
            guard !Task.isCancelled, self.sessionID == session else { return }
            guard let scan else { self.pictureStatus = "Could not read a frame from the video."; return }
            guard case .picture(let lit) = scan, let detected = PictureCrop.bars(across: [lit]).map(self.geometry.displayCrop) else {
                self.pictureStatus = "No black bars found in this frame. Try a brighter scene."; return
            }
            self.setCrop(detected)
            self.pictureStatus = "Cropped to the picture: \(Int((detected.width * 100).rounded()))% of the width, \(Int((detected.height * 100).rounded()))% of the height."
        }
    }
    func requestSnapshot(at url: URL, width: Int32, height: Int32) -> Bool {
        // VLC can report an output even before a movie has been loaded. Never
        // create a new player or accept a placeholder frame after teardown.
        guard hasVideo, let player = storedPlayer, player.state == .playing || player.state == .paused,
              player.hasVideoOut else { return false }
        return SeiunRequestVideoSnapshot(player, url.path, width, height)
    }

    /// One 480-pixel-wide snapshot of the frame VLC is showing, scanned for its lit region. Nil
    /// when VLC wrote no readable frame within three seconds.
    func scanCurrentFrame() async -> PictureScan? {
        guard hasVideo, !Task.isCancelled, player.state == .playing || player.state == .paused,
              player.hasVideoOut else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hoshi-picture-\(UUID().uuidString).png")
        // A snapshot VLC finishes after the wait is still removed.
        defer { Task.detached { try? await Task.sleep(for: .seconds(5)); try? FileManager.default.removeItem(at: url) } }
        guard requestSnapshot(at: url, width: 480, height: 0) else { return nil }
        // VLC writes the snapshot from its video thread; wait until the file decodes.
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return nil }
            if let scan = await PictureBounds.scan(at: url) {
                return scan
            }
        }
        return nil
    }
    /// First-play detection runs for real use only: tests keep the encoded picture.
    private var automaticPictureDetectionEnabled: Bool {
        #if DEBUG
        if Self.silentTestAudio { return false }
        #endif
        return VideoDefaults.detectBarsAutomatically
    }
    /// The first time a movie plays on any device, look for bars encoded into its frames.
    /// Sample several positions so an opening, a fade, or one dark scene cannot decide alone:
    /// the picture is the union of what every lit frame shows, and a frame lit to the edges
    /// means there are no bars. The result is saved like a manual choice: it applies once and
    /// never overrides what the user picks, and a run that sees no lit frame leaves the next
    /// open free to try again.
    private func detectPictureAutomatically(state: MovieState, session: UUID) {
        guard automaticPictureDetectionEnabled, state.pictureNeverChosen else { return }
        pictureDetection.start { [weak self] in
            var url: URL?
            // A video that never comes up, a lost drive, or a failed open ends the wait as well.
            for _ in 0..<240 where url == nil {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.sessionID == session, !Task.isCancelled, !self.externalUnavailable else { return }
                if self.hasVideo, !self.isOpening, self.videoSize.width > 0, self.videoSize.height > 0 { url = self.scopedURL }
            }
            guard let self, let url else { return }
            // Above full HD, a second decoder competing for bandwidth and video buffers can
            // drop frames. Sample the active output instead, without jumping around the file.
            let pixels = self.measuredVideoPixels ?? self.videoSize
            let usePlayback = pixels.width * pixels.height > 1920 * 1088
            let sampler = usePlayback ? nil : PictureSampler(url: url, library: SharedVLCLibrary(Self.activeLibrary), frame: pixels)
            var lit: [PictureCrop] = []
            var attempts = 0
            var lastTime: Double?
            for _ in 0..<6 where lit.count < 4 {
                guard self.sessionID == session, !Task.isCancelled, !self.externalUnavailable else { return }
                attempts += 1
                let scan: PictureScan?
                if let sampler {
                    scan = await sampler.scan(at: Double.random(in: 0.1...0.9))
                } else {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, self.sessionID == session else { return }
                    guard self.isPlaying, lastTime.map({ abs(self.time - $0) >= 1 }) ?? true else { continue }
                    lastTime = self.time
                    scan = await self.scanCurrentFrame()
                }
                if case .picture(let region)? = scan {
                    lit.append(region)
                    // The union can never shrink again once a frame reaches every edge.
                    if region.isFull { break }
                }
            }
            guard self.sessionID == session, !Task.isCancelled, let movie = self.movie, let store = self.store,
                  store.state(for: movie).pictureNeverChosen else { return }
            guard !lit.isEmpty else { Diagnostics.record("picture.auto_detect_undecided", ["attempts": .count(attempts)]); return }
            let bars = PictureCrop.bars(across: lit).map(self.geometry.displayCrop)
            // Never crop UHD from just one scene when the movie paused or ended early.
            if usePlayback, bars != nil, lit.count < 3 { return }
            self.setCrop(bars ?? .full, automatic: true)
            self.pictureNotice = bars
            self.pictureStatus = bars.map { "Black bars detected on first play: cropped to \(Int(($0.width * 100).rounded()))% of the width, \(Int(($0.height * 100).rounded()))% of the height." }
                ?? "No black bars found on first play; showing the frame as encoded."
            Diagnostics.record("picture.auto_detected", ["samples": .count(lit.count), "attempts": .count(attempts), "bars": .flag(bars != nil),
                                                         "width": .number(bars?.width ?? 1), "height": .number(bars?.height ?? 1)])
        }
    }
    /// The view VLC renders the picture into.
    func draw(in view: UIView, surfaceID: UUID? = nil, movieID: String? = nil) {
        if let surfaceID, surfaceID != videoSurfaceID { return }
        if let movieID, let movie, movie.id != movieID { return }
        attachedMovieID = movieID
        // Direct UIKit hosts also attach before open() replaces the decoder.
        attachedSurfaceID = videoSurfaceID
        hadAttachedSurface = true
        if let view = view as? VLCVideoContainer { view.setRendererScale(geometry.rendererScale) }
        if player.drawable as? UIView !== view { player.drawable = view }
    }
    func detach(_ view: UIView) {
        guard let player = storedPlayer, player.drawable as? UIView === view else { return }
        player.drawable = nil
        attachedSurfaceID = nil
        attachedMovieID = nil
    }
    var audioChoices: [VideoAudioChoice] {
        _ = audioTrackRevision
        guard movie != nil else { return [] }
        let tracks = player.audioTracks
        let selected = selectedTrack(in: tracks)?.index
        return tracks.enumerated().map { VideoAudioChoice(id: $0.offset, title: $0.element.trackName, selected: $0.offset == selected) }
    }
    func setAudioTrack(_ index: Int) {
        guard let movie, let store, let choice = VideoSentenceTrack(tracks: player.audioTracks, index: index) else { return }
        recordVideoEvent(.audioTrack, value: Double(index))
        Diagnostics.record("playback.audio_track_selected", ["index": .count(index)])
        chosenAudioTrack = choice
        audioSelectionApplied = true
        player.selectTrack(at: index, type: .audio)
        audioTrackRevision &+= 1
        store.update(movie.id) { $0.audioTrack = store.stamp(String(index)) }
    }
    /// Periodic saves wait for a seek to land; leaving, pausing, or backgrounding must save the
    /// target the user chose even while VLC is still confirming it.
    func saveProgress(force: Bool = false) {
        guard let movie, let store else { return }
        // A periodic checkpoint can already hold the exact final time. Still flush it on pause.
        defer { if force { store.progressSync.flush(store, id: movie.id) } }
        guard force || (resumeTime == nil && pendingSeek == nil),
              duration > 0 || time > 0 || lastSavedTime > 0, abs(time - lastSavedTime) > 0.05 else { return }
        lastSavedTime = time
        store.savePosition(time, duration: duration, id: movie.id, sessionAccount: playbackAccount)
        logStatus("playback.progress_saved")
    }
    private static func isStopped(_ player: VLCMediaPlayer) -> Bool {
        [VLCMediaPlayerState.stopped, .nothingSpecial].contains(player.state)
    }
    /// VLC now and then leaves a player in `stopping` for good, mostly at the end of a movie.
    /// Nothing the user or another app waits for may depend on it for longer than this.
    private static let stopLimit = Duration.seconds(3)
    private static func waitForStop(_ retiringPlayer: VLCMediaPlayer) async {
        let deadline = ContinuousClock.now + stopLimit
        while !isStopped(retiringPlayer), .now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }
    func close(preserveSurfaceTracking: Bool = false, recoveringEpisode: Bool = false) {
        sliderEditingChanged(false)
        if recoveringEpisode { videoStudy.episodes.suspend("decoder") }
        else { videoStudy.episodes.finish(position: time) }
        videoStudy.finish()
        if movie != nil { logStatus("playback.close_requested") }
        openingTask?.cancel(); openingTask = nil
        subtitleLoading?.cancel(); subtitleLoading = nil
        let retiringScan = pictureDetection.cancel()
        pictureDetection = VideoPictureDetection()
        saveProgress(force: true); timer?.invalidate(); timer = nil
        let retiringPlayer = player
        retiringPlayer.stop(); retiringPlayer.drawable = nil
        if !preserveSurfaceTracking {
            videoSurfaceID = UUID()
            attachedSurfaceID = nil
            attachedMovieID = nil
            hadAttachedSurface = false
        }
        let retiringAccess = externalAccess, retiringURL = scopedURL, retiringScope = hasScope
        // Every VLC player, including copied videos, can emit callbacks after stop() returns.
        // Retain its event handler and media until the actual stopped transition; releasing
        // the local player immediately caused a use-after-free in track-selection callbacks.
        Task { @MainActor in
            await Self.waitForStop(retiringPlayer)
            if Self.isStopped(retiringPlayer) { retiringPlayer.media = nil }
            await retiringScan?.value
            retiringAccess?.close()
            if retiringScope { retiringURL?.stopAccessingSecurityScopedResource() }
            while !Self.isStopped(retiringPlayer) { try? await Task.sleep(for: .seconds(1)) }
            retiringPlayer.media = nil
        }
        externalAccess = nil
        chosenAudioTrack = nil
        scopedURL = nil; hasScope = false; isPlaying = false; hasVideo = false; isOpening = false
        externalUnavailable = false; lastExternalCheck = 0; sessionID = UUID()
        geometry = VideoDisplayGeometry(pixels: .zero); measuredVideoPixels = nil
        decodedPictures = 0; displayedPictures = 0; lostPictures = 0; latePictures = 0; decodedAudioBlocks = 0; playedAudioBuffers = 0
        pausedPreview = VideoPausedPreview()
        resumeTime = nil; pendingSeek = nil; track = nil; movie = nil; time = 0; duration = 0; error = nil
        crop = .full; zoom = 1; pictureStatus = nil; pictureNotice = nil; subtitleOpacity = 0.58
        wantsPlayback = false; awaitingPlaybackStart = false; hasStarted = false; restartAfterStop = false
        stoppedWhileStartingAt = nil; stopDeadline = nil; awaitingReplayAudio = false; decoderStarting = false
        suspendedForBackground = false; needsFreshPlaybackAfterRecovery = false; reachedEnd = false
        wakeOutput = nil
        ankiSwitch = nil
        outputProgress = VideoOutputProgress()
        outputClock = VideoOutputClock()
        resumeRequest = nil; firstAudioWithoutPicture = nil
        sessionObservers.forEach(NotificationCenter.default.removeObserver); sessionObservers = []
        resumeAfterInterruption = false
        releaseAudioSession()
        VideoPlayerChrome.idleDisabled(false)
    }
}

/// VLC captures the drawable size before attaching its window view asynchronously. If SwiftUI
/// fits the picture in between, autoresizing starts from that obsolete size and keeps an offset.
/// Normalize the direct window view; its nested renderer still owns video aspect and placement.
final class VLCVideoContainer: UIView {
    private var loggedBounds = CGRect.null

    func setRendererScale(_ scale: CGSize) {
        let transform = CATransform3DMakeScale(scale.width, scale.height, 1)
        guard !CATransform3DEqualToTransform(layer.sublayerTransform, transform) else { return }
        layer.sublayerTransform = transform
        clipsToBounds = !CATransform3DIsIdentity(transform)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        Diagnostics.record("surface.window_changed", ["attached": .flag(window != nil), "width": .number(bounds.width), "height": .number(bounds.height)])
    }
    override func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        subview.frame = bounds
        Diagnostics.record("surface.renderer_attached", ["children": .count(subviews.count), "width": .number(bounds.width), "height": .number(bounds.height)])
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        for subview in subviews where subview.frame != bounds { subview.frame = bounds }
        if bounds != loggedBounds {
            loggedBounds = bounds
            Diagnostics.record("surface.layout", ["width": .number(bounds.width), "height": .number(bounds.height), "in_window": .flag(window != nil)])
        }
    }
}

struct VideoSurface: UIViewRepresentable {
    let playback: VideoPlaybackController
    let surfaceID: UUID
    let movieID: String

    func makeCoordinator() -> VideoPlaybackController { playback }
    func makeUIView(context: Context) -> UIView {
        let view = VLCVideoContainer(); view.backgroundColor = .black
        playback.draw(in: view, surfaceID: surfaceID, movieID: movieID)
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        playback.draw(in: view, surfaceID: surfaceID, movieID: movieID)
    }
    static func dismantleUIView(_ view: UIView, coordinator: VideoPlaybackController) {
        coordinator.detach(view)
    }
}
