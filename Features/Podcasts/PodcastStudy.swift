// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import ViewerCore

extension EnvironmentValues {
    @Entry var podcastStudyEvent: PodcastPopupStudy? = nil
}

/// Popup updates can arrive after a handoff. Tie each to the original playback
/// session and timeline position, even if the same recording gets reopened.
nonisolated struct PodcastPopupStudy: Equatable, Sendable {
    private weak var playback: PodcastPlayback?
    private let session: UUID
    private let cue: SubtitleCue

    @MainActor init?(playback: PodcastPlayback, cue: SubtitleCue) {
        guard let session = playback.studyItem?.session else { return nil }
        self.playback = playback
        self.session = session
        self.cue = cue
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.playback === rhs.playback && lhs.session == rhs.session && lhs.cue.id == rhs.cue.id
    }

    @MainActor func callAsFunction(_ event: MediaEpisodeEvent, _ source: String) {
        guard let playback, playback.studyItem?.session == session else { return }
        playback.recordStudyEvent(event, cue: cue, source: source)
    }
}

/// The original, its generated lesson and a local recording all have independent clocks.
/// Keep account identifiers, file paths and transcript content out of the journal.
@MainActor struct PodcastStudyItem {
    let session = UUID()
    let id: String
    var title: String
    let show: String?

    init(_ episode: PodcastEpisode, account: String, original: Bool, library: any PodcastMediaLibrary) {
        let local = library is LocalPodcastLibrary
        let kind = local ? "local" : original ? "original" : "lesson"
        id = ContentHash.text("\(kind)|\(account)|\(episode.id)")
        let name = PodcastRules.display(episode.title) ?? "Recording"
        title = local ? name : name + (original ? " · Original" : " · Lesson")
        show = PodcastRules.display((library as? PodcastStore)?.catalogue.shows.first { $0.id == episode.show }?.name)
    }
}

/// A single podcast journal serves both sources. The audio coordinator makes the two
/// players mutually exclusive. Opening a paused list never steals another player's clock.
@MainActor final class PodcastStudy {
    static let shared: PodcastStudy = {
        let isolated = HoshiAutomation.isTesting || HoshiAutomation.isDeviceAcceptance
        let root = isolated ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            : URL.applicationSupportDirectory.appendingPathComponent("PodcastStatistics", isDirectory: true)
        let defaults = isolated ? UserDefaults(suiteName: "podcast-fixture-" + root.lastPathComponent) : nil
        return PodcastStudy(root: root, defaults: defaults ?? .standard)
    }()

    let study: MediaStudy
    private weak var owner: PodcastPlayback?
    private var viewingStatistics = false
    private var suspended = true
    var currentID: String? { owner?.studyItem?.id }

    init(root: URL, defaults: UserDefaults = .standard) {
        study = MediaStudy(kind: .podcast, defaults: defaults)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        study.load(from: root.appendingPathComponent("PodcastStudy.json"))
        study.episodes.configure(root: root)
    }

    func setViewingStatistics(_ visible: Bool) {
        guard visible != viewingStatistics else { return }
        viewingStatistics = visible
        if let owner { sample(owner) }
    }

    func sample(_ playback: PodcastPlayback, studying: Bool = false) {
        guard let item = playback.studyItem else { return }
        let listening = playback.playing && playback.audioIsAdvancing
        let continuing = owner === playback && study.episodes.hasSession
        let studyingHere = playback.studyVisible && !viewingStatistics && (studying || continuing || !playback.studyEnded)
        guard playback.playing || studyingHere else {
            if owner === playback, !suspended {
                study.episodes.suspend(viewingStatistics ? "statistics" : "hidden")
                study.finish(reset: false)
                suspended = true
            }
            return
        }
        if owner !== playback {
            guard owner?.playing != true || playback.playing else { return }
            study.episodes.finish()
            study.finish()
            owner = playback
        }
        suspended = false
        let cues = listening ? playback.currentStudyCue.map { [$0] } ?? [] : []
        study.sample(playing: listening, cues: cues, time: playback.position, waiting: playback.playing && !listening)
        study.episodes.sample(id: item.id, title: item.title, show: item.show, position: playback.position,
            duration: playback.duration, rate: Double(playback.speed),
            phase: listening ? .playing : playback.playing ? .waiting : .paused,
            cues: cues, subtitleTime: playback.position)
    }

    func record(_ playback: PodcastPlayback, _ event: MediaEpisodeEvent, cue: SubtitleCue?,
                source: String, value: Double?) {
        if owner !== playback || !study.episodes.hasSession {
            guard event != .cardSent && event != .cardFailure else { return }
            // Keep time to first finish fixed. Closing the transcript or inspecting
            // statistics after completion shouldn't by itself create another session.
            if playback.studyEnded && ![.wordTap, .translationOpen, .subtitleJump, .seek].contains(event) { return }
            sample(playback, studying: true)
        }
        guard owner === playback, !viewingStatistics || playback.playing else { return }
        if !suspended {
            if event == .input || event == .wordTap || event == .translationView {
                study.activity(lookup: event == .wordTap, translation: event == .translationView)
            }
            if event == .seek, let value, value < playback.position {
                study.resetPass()
                study.episodes.resetCues()
            }
        }
        study.episodes.record(event, position: playback.position, cue: cue, source: source, value: value)
    }

    func finish(_ playback: PodcastPlayback, reason: MediaEpisodeEvent) {
        guard owner === playback else { return }
        study.episodes.finish(reason, position: playback.position)
        study.finish()
        suspended = true
        if reason != .completed { owner = nil }
    }
}

/// Keep timing after the transcript closes without retaining Japanese text,
/// English, or reading annotations in the audio player.
nonisolated struct PodcastStudyTiming: Sendable {
    let start: Double
    let end: Double

    init(_ line: PodcastTranscriptLine) {
        start = line.start
        end = line.end
    }

    static func read(_ url: URL, episodeID: String) -> [Self]? {
        guard !Task.isCancelled,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= PodcastTranscript.maximumBytes,
              let data = try? Data(contentsOf: url), !Task.isCancelled,
              let transcript = PodcastTranscript.parse(data: data, episodeID: episodeID),
              !Task.isCancelled else { return nil }
        return transcript.lines.map(Self.init)
    }

    func cue(at index: Int) -> SubtitleCue {
        SubtitleCue(start: start, end: end, text: "", ordinal: index)
    }
}

extension PodcastTranscript {
    /// The journal only needs the line's position in the timeline.
    func studyCue(_ index: Int) -> SubtitleCue? {
        guard lines.indices.contains(index) else { return nil }
        return PodcastStudyTiming(lines[index]).cue(at: index)
    }
}
