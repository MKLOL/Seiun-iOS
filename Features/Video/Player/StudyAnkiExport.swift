// SPDX-License-Identifier: GPL-3.0-or-later
#if SEIUN_MAC_BUILD
import Foundation
import ViewerCore

@MainActor enum StudyAnkiExport {
    private enum Failure: LocalizedError {
        case duplicate, missing, audio, picture

        var errorDescription: String? {
            switch self {
            case .duplicate: "Already in Anki. Remove this word from the queue or change your duplicate settings."
            case .missing: "Add the original video back to your library to export this word."
            case .audio: "Couldn’t extract sentence audio. Check the video and its audio track."
            case .picture: "Couldn’t get the video frame. Check that the original video is available."
            }
        }
    }

    static func canExport(_ playback: VideoPlaybackController) -> Bool {
        !playback.intendsToPlay && !playback.isPlaying && !playback.isOpening
    }

    static func setupMessage(_ anki: AnkiManager) -> String? {
        guard anki.useAnkiConnect else { return "Enable AnkiConnect in Settings → Anki to add cards in bulk." }
        if anki.isConnecting { return "Connecting to Anki…" }
        guard anki.isAnkiConnectReachable else { return "Open Anki, then connect in Settings → Anki." }
        guard anki.canAddNotes else { return "Choose a deck and note type in Settings → Anki." }
        guard anki.needsSasayakiAudio, anki.needsVideoPicture else {
            return "In Settings → Anki, map {sasayaki-audio} and {video-screenshot} to include the clip and picture."
        }
        return nil
    }

    static func run(library: VideoLibraryStore, playback: VideoPlaybackController, config: UserConfig,
                    selected: Set<UUID>, lookup: StudyWordLookup.Settings) async {
        let store = library.studyMarks
        let anki = AnkiManager.shared
        guard setupMessage(anki) == nil else { return }
        let destination = anki.popupSettings, tags = anki.tags
        func allowed() -> Bool {
            !Task.isCancelled && !store.stopping && canExport(playback) && anki.popupSettings == destination
                && anki.tags == tags && setupMessage(anki) == nil && lookup == StudyWordLookup.Settings(config)
        }
        await store.runBatch(only: selected, while: allowed) { item, word in
            let subtitle = item.subtitle
            guard let movie = library.movies.first(where: { $0.id == subtitle.movieID }) else { throw Failure.missing }
            if !anki.allowDupes, await anki.checkDuplicate(word: word.expression) { throw Failure.duplicate }
            guard allowed() else { throw CancellationError() }
            let content = try await StudyWordLookup.content(for: word, in: subtitle.text, config: config)
            guard allowed() else { throw CancellationError() }
            guard let time = subtitle.frameTime, let track = subtitle.audioTrack,
                  let clip = SentenceAudioClip(videoCue: subtitle.cue, delay: subtitle.delay, duration: subtitle.duration),
                  let audio = await clip.record(movie: movie, root: library.root, track: track), !audio.isEmpty
            else { throw Failure.audio }
            guard allowed() else { throw CancellationError() }
            guard let picture = await StudyFrameCapture.jpeg(movie: movie, root: library.root, time: time,
                crop: subtitle.crop, geometry: subtitle.geometry) else { throw Failure.picture }
            let sentence = subtitle.text
            let translation = subtitle.markdown ?? store.items.first { $0.id == item.id }?.subtitle.markdown
            let video = VideoAnkiFields(sentence: sentence, tokens: subtitle.tokens, translation: translation, picture: picture)
            let title = "\(subtitle.title) · \(TimeLabel.format(subtitle.start))"
            let context = MiningContext(sentence: sentence, documentTitle: title, coverURL: nil,
                                        sasayakiAudioData: audio, video: video, requiresStudyMedia: true)
            return {
                guard allowed() else { return MinedCard() }
                return await anki.addNote(content: content, context: context, isSourceCurrent: allowed)
            }
        }
    }
}
#endif
