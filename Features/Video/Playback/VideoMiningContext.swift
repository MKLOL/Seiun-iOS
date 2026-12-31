import CoreImage
import Foundation
import ImageIO
import SwiftUI
import ViewerCore
import VLCKit

extension EnvironmentValues {
    @Entry var videoMiningContext: VideoMiningContext? = nil
}

/// Only the active subtitle lookup tree receives the current picture. Never seek, start playback,
/// re-open an external file, or capture the screen (which also contains the dictionary).
@MainActor struct VideoMiningContext {
    private weak var playback: VideoPlaybackController?
    private let session: UUID
    private let track: String?
    private let time: Double
    private let delay: Double
    private let seekRevision: Int?
    private let audioTrack: VideoSentenceTrack?
    private let audioTrackRevision: Int
    private let cue: SubtitleCue
    private let translation: String?
    private let remainsSelected: @MainActor () -> Bool

    init(cue: SubtitleCue, playback: VideoPlaybackController, translation: String?,
         remainsSelected: @escaping @MainActor () -> Bool = { true }) {
        self.remainsSelected = remainsSelected
        self.playback = playback
        session = playback.playbackSessionID
        track = playback.track?.fingerprint
        time = playback.time
        delay = playback.delay
        seekRevision = playback.settledSeekRevision
        audioTrack = VideoSentenceTrack(player: playback.player)
        audioTrackRevision = playback.audioTrackRevision
        self.cue = cue
        self.translation = translation
    }

    /// The card's source uses movie time, including pauses on a lingering
    /// subtitle. Subtitle delay only changes the boundaries of the sound.
    func sourceTitle(_ title: String) -> String {
        let seconds = Int(min(1_000_000_000, max(0, time.isFinite ? time : 0)))
        return "\(title) · \(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }

    var isCurrent: Bool {
        guard let playback, let seekRevision, playback.error == nil else { return false }
        return !Task.isCancelled && remainsSelected() && playback.playbackSessionID == session && playback.movie != nil
            && !playback.intendsToPlay && !playback.isPlaying && !playback.isBackgroundSuspended
            && playback.settledSeekRevision == seekRevision && abs(playback.time - time) <= 0.05 && playback.delay == delay
            && playback.track?.fingerprint == track && playback.displayedCues.contains(cue)
            && playback.audioTrackRevision == audioTrackRevision
            && VideoSentenceTrack(player: playback.player) == audioTrack
    }

    /// A card may request sound after waiting for its picture. Use the same paused
    /// cue, offset and audio selection for both, even when several subtitles overlap.
    func sentenceAudio(root: URL) -> @MainActor () async -> Data? {
        { [self] in
            guard isCurrent, let playback, let movie = playback.movie, let audioTrack,
                  let clip = SentenceAudioClip(videoCue: cue, delay: delay,
                                               duration: playback.duration > 0 ? playback.duration : nil) else { return nil }
            let recording = await clip.record(movie: movie, root: root, track: audioTrack)
            return isCurrent ? recording : nil
        }
    }

    /// Anki can finish handing off a draft after the popup disappears or the scene
    /// goes inactive. Attribute that outcome only to the session that sent it.
    func record(_ kind: MediaEpisodeEvent, source: String) {
        guard let playback, playback.playbackSessionID == session, playback.track?.fingerprint == track,
              kind == .cardSent || kind == .cardFailure || isCurrent else { return }
        playback.recordVideoEvent(kind, cue: cue, source: source)
    }

    /// Sound preparation and starting the local media server can outlive a lookup.
    /// Recheck at the actual app switch, before UIKit can background our scene.
    func openAnkiMobile(_ open: @MainActor () async -> Bool) async -> Bool {
        guard let playback, isCurrent else { return false }
        return await playback.openAnkiMobile(open)
    }

    func prepare(includePicture: Bool) async -> VideoAnkiFields? {
        guard let playback, isCurrent else { return nil }
        let image = includePicture ? await Self.capture(playback, isCurrent: { isCurrent }) : nil
        guard isCurrent else { return nil }
        return VideoAnkiFields(sentence: Furigana.stripInlineReadings(cue.text), tokens: playback.subtitleTokens(for: cue),
                               translation: translation, picture: image)
    }

    /// The caller binds the capture to either a subtitle lookup or an explicit frame request.
    /// Both paths validate the original playback session before and after VLC writes its frame.
    static func capture(_ playback: VideoPlaybackController, isCurrent: @MainActor () -> Bool) async -> Data? {
        // VLC can take a moment to acknowledge a pause at a cue boundary.
        for _ in 0..<20 {
            guard isCurrent(), !Task.isCancelled else { return nil }
            if playback.player.state == .paused && !playback.isOpening { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let player = playback.player
        guard isCurrent(), !Task.isCancelled, !playback.isOpening, player.state == .paused, player.hasVideoOut else { return nil }
        let time = playback.time, geometry = playback.geometry, crop = playback.crop
        let size = player.videoSize
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, 1280 / max(size.width, size.height))
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("seiun-card-\(UUID().uuidString).png")
        defer {
            try? FileManager.default.removeItem(at: path)
            // A cancelled request can still finish writing after the popup is gone.
            Task.detached {
                try? await Task.sleep(for: .seconds(5))
                try? FileManager.default.removeItem(at: path)
            }
        }
        guard playback.requestSnapshot(at: path, width: Int32(max(1, size.width * scale)),
                                       height: Int32(max(1, size.height * scale))) else { return nil }
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(50))
            guard isCurrent(), !Task.isCancelled, playback.player === player, abs(playback.time - time) <= 0.05 else { return nil }
            if FileManager.default.fileExists(atPath: path.path),
               let jpeg = await Self.picture(at: path, crop: crop, geometry: geometry) {
                guard isCurrent(), !Task.isCancelled, playback.player === player,
                      abs(playback.time - time) <= 0.05 else { return nil }
                return jpeg
            }
        }
        return nil
    }

    nonisolated private static let imageContext = CIContext(options: [.cacheIntermediates: false])

    /// Preserve the chosen crop, without applying transient player zoom. The VLC request
    /// bounds both dimensions. Wait for a complete PNG before decoding it off the main actor.
    @concurrent static func picture(at url: URL, crop: PictureCrop, geometry: VideoDisplayGeometry? = nil) async -> Data? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let pixels = CGSize(width: image.width, height: image.height)
        return picture(image: image, crop: crop, size: geometry?.size ?? .zero,
                       orientation: geometry?.snapshotOrientation(for: pixels) ?? .up)
    }

    nonisolated static func picture(image original: CGImage, crop: PictureCrop, size: CGSize,
                                    orientation: CGImagePropertyOrientation) -> Data? {
        var image = original
        // Crops are normalized in display space. Bake rotation, reflection and pixel aspect
        // into the JPEG since Anki and the frame translation service consume plain pixels.
        // Missing display metadata leaves the decoded image at its native aspect ratio.
        let pixels = CGSize(width: image.width, height: image.height)
        if size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite {
            let scale = min(1, max(pixels.width, pixels.height) / max(size.width, size.height))
            let target = CGSize(width: max(1, (size.width * scale).rounded()),
                                height: max(1, (size.height * scale).rounded()))
            if orientation != .up || pixels != target {
                let upright = CIImage(cgImage: image).oriented(orientation)
                let frame = upright.transformed(by: CGAffineTransform(scaleX: target.width / upright.extent.width,
                                                                     y: target.height / upright.extent.height))
                guard let displayed = imageContext.createCGImage(frame, from: CGRect(origin: .zero, size: target)) else { return nil }
                image = displayed
            }
        }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let region = crop.rect(in: bounds.size).integral.intersection(bounds)
        guard region.width > 1, region.height > 1, let cropped = image.cropping(to: region) else { return nil }
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(output, cropped, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(output) ? data as Data : nil
    }
}

struct VideoAnkiFields {
    let sentence: String
    let readings: String
    let translation: String
    let picture: Data?

    init(sentence: String, tokens: [RubyToken], translation: String?, picture: Data?) {
        self.sentence = sentence
        self.readings = Furigana.html(tokens, showReadings: true)
        self.translation = Self.translationHTML(translation ?? "")
        self.picture = picture
    }

    /// Resolve only untouched Lapis defaults for this one card. Custom templates, other
    /// sources and the saved mapping dictionary remain unchanged.
    func mappings(_ templates: [String: String], model: AnkiNoteType) -> [String: String] {
        guard !templates.isEmpty, AnkiFieldMapper.isLapis(model.name, fields: model.fields) else { return templates }
        // Switching only Picture to the video-only marker must keep automatic
        // sentence readings and translations on both Lapis variants.
        let defaults = AnkiFieldMapper.automaticMappings(model.name, fields: model.fields)
        var comparable = templates
        for (field, value) in templates where defaults[field] == Handlebars.bookCover.rawValue {
            if value.trimmingCharacters(in: .whitespacesAndNewlines) == Handlebars.videoScreenshot.rawValue {
                comparable[field] = defaults[field]
            }
        }
        guard comparable == defaults else { return templates }
        var fields = templates
        if let field = model.fields.first(where: { AnkiFieldMapper.role($0) == "SentenceFurigana" }) {
            fields[field] = Handlebars.sentenceFurigana.rawValue
        }
        if !translation.isEmpty {
            if let field = model.fields.first(where: { AnkiFieldMapper.role($0) == "SentenceTranslation" }) {
                fields[field] = Handlebars.sentenceTranslation.rawValue
            } else if let field = model.fields.first(where: { AnkiFieldMapper.role($0) == "Glossary" }) {
                fields[field] = "{glossary}<br><b>Sentence translation</b><br>{sentence-translation}"
            }
        }
        return fields
    }

    /// Reuse the translation panel's Markdown parser. Never export raw markup or links
    /// from imported subtitle files as executable Anki HTML.
    private static func translationHTML(_ markdown: String) -> String {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        guard let parsed = try? VideoStudyNotesParser().attributedString(for: markdown) else {
            return Furigana.escape(markdown).replacingOccurrences(of: "\n", with: "<br>")
        }
        return parsed.runs.map { run in
            var text = Furigana.escape(String(parsed.characters[run.range])).replacingOccurrences(of: "\n", with: "<br>")
            if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true { text = "<b>\(text)</b>" }
            if run.inlinePresentationIntent?.contains(.emphasized) == true { text = "<i>\(text)</i>" }
            return text
        }.joined()
    }
}
