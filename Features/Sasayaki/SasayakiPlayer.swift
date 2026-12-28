//
//  SasayakiPlayer.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import AVFoundation
import MediaPlayer
import SwiftUI

struct CueTimeline {
    private let cues: [SasayakiMatch]
    
    init(match: SasayakiMatchData? = nil) {
        cues = match?.matches ?? []
    }
    
    func nextCue(after time: Double) -> Double? {
        var index = findCue(time)
        if index < cues.count, cues[index].startTime == time {
            index += 1
        }
        return index < cues.count ? cues[index].startTime : nil
    }
    
    func prevCue(before time: Double) -> Double? {
        let index = findCue(time)
        return index > 0 ? cues[index - 1].startTime : nil
    }
    
    func cue(at time: Double) -> SasayakiMatch? {
        let index = findCue(time)
        if index < cues.count, abs(cues[index].startTime - time) <= 0.01 {
            return cues[index]
        }
        if index == 0 {
            return nil
        }
        let cue = cues[index - 1]
        return time <= cue.endTime ? cue : nil
    }
    
    private func findCue(_ time: Double) -> Int {
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].startTime < time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}

@Observable
@MainActor
class SasayakiPlayer {
    var errorMessage: String?
    var isRestoring = false
    
    var matchData: SasayakiMatchData?
    var timeline = CueTimeline()
    
    var playback = SasayakiPlaybackData(lastPosition: 0)
    var currentTime: Double = 0
    var duration: Double = 0
    private let audioOwner = UUID()
    var isPlaying = false {
        didSet {
            updateIdleTimerDisabled()
            if !isPlaying { LongFormAudioCoordinator.shared.end(owner: audioOwner) }
        }
    }
    var stopPlaybackTime: Double?
    var lastUpdate = -1
    
    var delay: Double = 0 {
        didSet {
            guard !isRestoring else { return }
            savePlayback()
            updateCue(for: currentTime)
        }
    }
    var rate: Float = 1 {
        didSet {
            guard !isRestoring else { return }
            savePlayback()
            player?.defaultRate = rate
            if isPlaying {
                player?.rate = rate
            }
        }
    }
    var autoScroll: Bool { UserDefaults.standard.object(forKey: "sasayakiAutoScroll") as? Bool ?? true }
    
    var currentCue: SasayakiMatch?
    var pendingCue: SasayakiMatch?
    var chapterTransition = false
    var visualUpdatesSuspended = false
    var shouldResume = false
    var resumeAfterInterruption = false
    var hasPlayedOnce = false
    /// Playback ran to the end of the recording, where AVPlayer ignores another play.
    private var ended = false
    var player: AVPlayer?
    var nowPlayingSession: MPNowPlayingSession?
    var timeObserver: Any?
    var endObserver: NSObjectProtocol?
    var interruptionObserver: NSObjectProtocol?
    var routeObserver: NSObjectProtocol?
    var audioURL: URL?
    var artwork: MPMediaItemArtwork?
    
    var hasAudio: Bool { player != nil }
    var hasMatch: Bool { matchData != nil }
    
    let bookMetadata: BookMetadata?
    let rootURL: URL
    let bridge: WebViewBridge
    let loadChapter: (Int, Double) -> Void
    let getCurrentIndex: () -> Int
    
    init(rootURL: URL, bridge: WebViewBridge, loadChapter: @escaping (Int, Double) -> Void, getCurrentIndex: @escaping () -> Int) {
        self.rootURL = rootURL
        self.bridge = bridge
        self.loadChapter = loadChapter
        self.getCurrentIndex = getCurrentIndex
        self.bookMetadata = BookStorage.loadMetadata(root: rootURL)
        
        matchData = BookStorage.loadSasayakiMatch(root: rootURL)
        if !hasMatch {
            return
        }
        timeline = CueTimeline(match: matchData)
        reloadPlayback()
    }
    
    func reloadPlayback() {
        // A remote bookmark or foreground import must not rewind an audiobook in progress.
        // Its live player remains the authority until playback is paused.
        guard hasMatch, !isPlaying else { return }
        isRestoring = true
        playback = BookStorage.loadSasayakiPlayback(root: rootURL) ?? SasayakiPlaybackData(lastPosition: 0)
        currentTime = (0..<36_000_000).contains(playback.lastPosition) ? playback.lastPosition : 0
        delay = (-2...2).contains(playback.delay) ? playback.delay : 0
        rate = (0.5...1.5).contains(playback.rate) ? playback.rate : 1
        lastUpdate = Int(min(currentTime, Double(Int.max / 2)).rounded(.down))
        isRestoring = false
        // A player that is already loaded would otherwise resume from its old place and save
        // that over the position that was just imported.
        if player != nil {
            player?.defaultRate = rate
            seek(seconds: currentTime, updateCue: false)
        }
    }
    
    func importAudio(from url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        teardown()
        
        let bookmark: Data
        do {
            bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            if accessed { url.stopAccessingSecurityScopedResource() }
            throw error
        }
        playback.audioBookmark = bookmark
        savePlayback()
        
        audioURL = url
        errorMessage = nil
        setupPlayer(url: url)
    }
    
    func cues(for chapterIndex: Int) -> String {
        let cues = matchData?.matches
            .filter { $0.chapterIndex == chapterIndex }
            .map { SasayakiCueRange(id: $0.id, start: $0.start, length: $0.length) } ?? []
        let data = try? JSONEncoder().encode(cues)
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }
    
    func togglePlayback() {
        isPlaying ? pausePlayback() : startPlayback()
    }
    
    func updateIdleTimerDisabled() {
        ScreenAwake.set(.audiobook, isPlaying && autoScroll)
    }
    
    func nextCue() {
        stopPlaybackTime = nil
        let next = timeline.nextCue(after: currentCue?.startTime ?? currentTime - delay)
        guard let next else { return }
        seek(seconds: next + delay)
    }
    
    func prevCue() {
        stopPlaybackTime = nil
        let previous = timeline.prevCue(before: currentCue?.startTime ?? max(0, currentTime - delay)) ?? 0
        seek(seconds: previous + delay)
    }
    
    func handleRestoreCompleted(currentIndex: Int) {
        guard hasMatch, !visualUpdatesSuspended else { return }
        guard chapterTransition else {
            // The same chapter was drawn again, as after a fold, a rotation or a lost web process.
            // The new page has no highlight; bring it back without moving the reading place.
            if currentCue != nil, let cue = timeline.cue(at: currentTime - delay), cue.chapterIndex == currentIndex {
                displayCue(cue, reveal: false)
            }
            return
        }
        
        let cue: SasayakiMatch?
        if let active = timeline.cue(at: currentTime - delay), active.chapterIndex == currentIndex {
            cue = active
        } else if let pendingCue, pendingCue.chapterIndex == currentIndex {
            cue = pendingCue
        } else {
            cue = nil
        }
        
        let resume = shouldResume
        chapterTransition = false
        shouldResume = false
        pendingCue = nil
        
        if let cue {
            displayCue(cue, reveal: autoScroll && hasPlayedOnce)
        } else {
            clearDisplayedCue()
        }
        
        if resume {
            startPlayback()
        }
    }
    
    func prepareTransition() {
        // WebKit can defer its restore callback while the app is backgrounded. The audio
        // timeline must keep advancing independently of that visual chapter transition.
        shouldResume = false
        chapterTransition = true
        clearDisplayedCue()
    }
    
    func findCue(chapterIndex: Int, offset: Int) -> SasayakiMatch? {
        guard let matches = matchData?.matches else { return nil }
        var low = 0
        var high = matches.count
        while low < high {
            let mid = (low + high) / 2
            let m = matches[mid]
            if m.chapterIndex < chapterIndex || (m.chapterIndex == chapterIndex && m.start + m.length <= offset) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return (low < matches.count && matches[low].chapterIndex == chapterIndex && matches[low].start <= offset) ? matches[low] : nil
    }
    
    func playCue(from cue: SasayakiMatch, stop: Bool) {
        stopPlaybackTime = nil
        if isPlaying {
            pausePlayback()
        }
        seek(
            seconds: cue.startTime + delay,
            startPlayback: true,
            updateCue: false,
            stopPlaybackTime: stop ? cue.endTime + delay : nil
        )
    }
    
    func teardown() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        
        if let token = timeObserver, let player {
            player.removeTimeObserver(token)
        }
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = routeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        
        player = nil
        timeObserver = nil
        endObserver = nil
        interruptionObserver = nil
        routeObserver = nil
        isPlaying = false
        ended = false
        duration = 0
        stopPlaybackTime = nil
        artwork = nil
        
        clearDisplayedCue()
        if let center = nowPlayingSession?.remoteCommandCenter {
            center.playCommand.removeTarget(nil)
            center.pauseCommand.removeTarget(nil)
            center.togglePlayPauseCommand.removeTarget(nil)
            center.previousTrackCommand.removeTarget(nil)
            center.nextTrackCommand.removeTarget(nil)
            center.changePlaybackPositionCommand.removeTarget(nil)
        }
        nowPlayingSession = nil
        LongFormAudioCoordinator.deactivateAudioIfInactive()
        
        if let url = audioURL {
            url.stopAccessingSecurityScopedResource()
            audioURL = nil
        }
    }
    
    func cueSentenceAudio(_ cue: SasayakiMatch, sentence: String) async -> Data? {
        guard let url = audioURL else {
            return nil
        }
        
        let range = expandCue(cue, sentence: sentence)
        // Never export an entire chapter when a subtitle or a restored match
        // has the wrong end time. Preserve valid sentence boundaries.
        guard let clip = Self.miningClip(sentence: range, cue: (cue.startTime, cue.endTime), delay: delay) else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return await clip.record(recording: url)
    }

    /// The whole sentence, or of one that is too long for a card only the line that was looked up.
    nonisolated static func miningClip(sentence: (start: Double, end: Double), cue: (start: Double, end: Double),
                                       delay: Double) -> SentenceAudioClip? {
        miningClip(start: sentence.start + delay, end: sentence.end + delay) ?? miningClip(start: cue.start + delay, end: cue.end + delay)
    }

    nonisolated static func miningClip(start: Double, end: Double) -> SentenceAudioClip? {
        guard start.isFinite, end.isFinite, end - max(0, start) <= 30 else { return nil }
        return SentenceAudioClip(start: start, end: end)
    }

    private func expandCue(_ cue: SasayakiMatch, sentence: String) -> (start: Double, end: Double) {
        guard let cues = matchData?.matches.filter({ $0.chapterIndex == cue.chapterIndex }),
              let index = cues.firstIndex(where: { $0.id == cue.id }) else {
            return (cue.startTime, cue.endTime)
        }
        
        var start = index
        var end = index
        let filteredSentence = sentence.filtered()
        while start > cues.startIndex, filteredSentence.contains(cues[start - 1].text.filtered()) { start -= 1 }
        while end < cues.index(before: cues.endIndex), filteredSentence.contains(cues[end + 1].text.filtered()) { end += 1 }
        return (cues[start].startTime, cues[end].endTime)
    }
    
    /// Plays on from the current place, or from the start once the book is finished.
    private func startPlayback() {
        guard let player else { return }
        let end = player.currentItem?.duration.seconds ?? .nan
        guard currentTime > 0, !ended, !end.isFinite, let asset = player.currentItem?.asset else {
            startPlayback(end: end)
            return
        }
        // Pressed before the player knows how long the recording is.
        Task { [weak self] in
            let end = (try? await asset.load(.duration))?.seconds ?? .nan
            guard let self, self.player === player, !self.isPlaying else { return }
            self.startPlayback(end: end)
        }
    }

    private func startPlayback(end: Double) {
        // A book that is opened again is at its end up to a second early: its place is saved to the second.
        if ended || currentTime >= end - (hasPlayedOnce ? 0.1 : 1) {
            seek(seconds: 0, startPlayback: true)
        } else {
            startPlaybackHere()
        }
    }

    private func startPlaybackHere() {
        guard let player else { return }
        LongFormAudioCoordinator.shared.begin(owner: audioOwner) { [weak self] in self?.pausePlayback() }
        setupNowPlayingSession()
        nowPlayingSession?.becomeActiveIfPossible()
        isPlaying = true
        hasPlayedOnce = true
        LongFormAudioCoordinator.activateAudio(category: .playback, mode: .spokenAudio) { [weak self] error in
            guard let self, self.isPlaying, self.player === player else { return }
            if let error {
                self.errorMessage = error.localizedDescription
                self.pausePlayback()
                return
            }
            player.play()
        }
    }
    
    private func pausePlayback() {
        guard let player else { return }
        player.pause()
        isPlaying = false
        LongFormAudioCoordinator.deactivateAudioIfInactive()
    }
    
    private func tick(_ seconds: Double) {
        guard seconds.isFinite else { return }
        let clamped = max(0, seconds)
        currentTime = clamped
        
        if let duration = player?.currentItem?.duration.seconds, duration.isFinite, duration > 0 {
            self.duration = duration
        }
        
        if let stopTime = stopPlaybackTime, clamped >= stopTime {
            stopPlaybackTime = nil
            if isPlaying {
                pausePlayback()
            }
        }
        
        let second = Int(min(clamped, Double(Int.max / 2)).rounded(.down))
        if second != lastUpdate {
            lastUpdate = second
            playback.lastPosition = clamped
            savePlayback()
        }
        
        updateCue(for: clamped)
    }
    
    private func seek(seconds: Double, startPlayback: Bool = false, updateCue: Bool = true, stopPlaybackTime: Double? = nil) {
        guard let player, seconds.isFinite, seconds < 36_000_000 else { return }
        let seconds = max(0, seconds)
        ended = false

        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stopPlaybackTime = stopPlaybackTime
                if updateCue {
                    self.tick(seconds)
                } else {
                    self.currentTime = seconds
                }
                
                if startPlayback {
                    self.startPlaybackHere()
                }
            }
        }
    }
    
    private func setupPlayer(url: URL) {
        let item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        player?.isMuted = VideoDefaults.isTestRun // simulators play through the Mac's speakers
        player?.defaultRate = rate
        player?.seek(
            to: CMTime(seconds: currentTime, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
        
        timeObserver = player?.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.125, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in self?.tick(time.seconds) }
        }
        
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stopPlaybackTime = nil
                self.isPlaying = false
                self.ended = true
                LongFormAudioCoordinator.deactivateAudioIfInactive()
            }
        }
        
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue)
            else { return }
            let options = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                self?.handleInterruption(type, options: options)
            }
        }

        // iOS interrupts only the app shown in Now Playing when its headphones are removed.
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                    == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.pausePlayback()
            }
        }
        
        setupArtwork(from: item.asset)
    }
    
    private func setupNowPlayingSession() {
        guard let player, nowPlayingSession == nil else { return }
        let item = player.currentItem
        player.replaceCurrentItem(with: nil)
        nowPlayingSession = MPNowPlayingSession(players: [player])
        nowPlayingSession?.automaticallyPublishesNowPlayingInfo = true
        configureRemoteCommandCenter(nowPlayingSession!.remoteCommandCenter)
        player.replaceCurrentItem(with: item)
        nowPlayingSession?.becomeActiveIfPossible()
    }
    
    func restoreAudio() {
        guard let bookmark = playback.audioBookmark else { return }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, relativeTo: nil, bookmarkDataIsStale: &isStale) else { return }
        guard url.startAccessingSecurityScopedResource() else { return }
        teardown()
        if isStale {
            playback.audioBookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            savePlayback()
        }
        audioURL = url
        setupPlayer(url: url)
    }
    
    private func savePlayback() {
        playback.delay = delay
        playback.rate = rate
        try? BookStorage.save(playback, inside: rootURL, as: FileNames.sasayakiPlayback)
    }
    
    private func updateCue(for time: Double) {
        guard hasAudio, hasMatch, !chapterTransition, !visualUpdatesSuspended else { return }
        
        let lookupTime = time - delay
        guard let cue = timeline.cue(at: lookupTime) else {
            clearDisplayedCue()
            return
        }
        
        if cue.id == currentCue?.id {
            return
        }
        
        let currentIndex = getCurrentIndex()
        if cue.chapterIndex == currentIndex {
            displayCue(cue, reveal: autoScroll && hasPlayedOnce)
        } else if autoScroll, hasPlayedOnce {
            currentCue = cue
            pendingCue = cue
            loadChapter(cue.chapterIndex, 0)
        } else {
            clearDisplayedCue()
        }
    }
    
    private func displayCue(_ cue: SasayakiMatch, reveal: Bool) {
        currentCue = cue
        bridge.send(.highlightSasayakiCue(id: cue.id, reveal: reveal))
    }
    
    private func clearDisplayedCue() {
        guard currentCue != nil else { return }
        currentCue = nil
        bridge.send(.clearSasayakiCue)
    }
    
    private func handleInterruption(_ type: AVAudioSession.InterruptionType, options: UInt) {
        switch type {
        case .began:
            resumeAfterInterruption = isPlaying
            pausePlayback()
        case .ended:
            let resume = resumeAfterInterruption && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            resumeAfterInterruption = false
            if resume, !LongFormAudioCoordinator.shared.isActive {
                startPlayback()
            }
        @unknown default:
            break
        }
    }
    
    // MediaPlayer can deliver headset or lock screen events off the main queue.
    // Read the event here and move only the requested action to the main actor.
    private func configureRemoteCommandCenter(_ center: MPRemoteCommandCenter) {
        center.playCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.startPlayback() }
            return .success
        }
        center.pauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.pausePlayback() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.togglePlayback() }
            return .success
        }
        center.previousTrackCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.prevCue() }
            return .success
        }
        center.nextTrackCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.nextCue() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let time = event.positionTime
            guard time.isFinite else { return .commandFailed }
            Task { @MainActor in self?.seek(seconds: time) }
            return .success
        }
    }
    
    private func setupArtwork(from asset: AVAsset) {
        let coverURL = bookMetadata?.coverURL
        Task { [weak self] in
            let metadata = try? await asset.load(.metadata)
            let artworkItem = AVMetadataItem
                .metadataItems(from: metadata ?? [], filteredByIdentifier: .commonIdentifierArtwork)
                .first
            let artworkData = try? await artworkItem?.load(.dataValue)
            
            let image: UIImage? = await Task.detached(priority: .utility) {
                artworkData.flatMap(UIImage.init(data:)) ??
                coverURL
                    .flatMap { try? Data(contentsOf: $0) }
                    .flatMap(UIImage.init(data:))
            }.value
            
            guard let self, let image else { return }
            self.artwork = Self.makeArtwork(from: image)
            self.updateNowPlayingInfo()
        }
    }
    
    private func updateNowPlayingInfo() {
        guard let item = player?.currentItem else { return }
        
        var info: [String: Any] = [:]
        
        if let title = bookMetadata?.title, !title.isEmpty {
            info[MPMediaItemPropertyTitle] = title
        }
        if let artwork = artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        
        item.nowPlayingInfo = info
    }
    
    private static nonisolated func makeArtwork(from image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
