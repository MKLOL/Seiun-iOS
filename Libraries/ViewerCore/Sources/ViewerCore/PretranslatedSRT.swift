// Hoshi Video’s Hoshi SRT v1 format. SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A translation sidecar uses the source track's cue numbers and exact millisecond timings.
/// Partial files are allowed; duplicate numbers, changed timings, and malformed blocks are rejected.
public enum PretranslatedSRT {
    public static let model = "Imported SRT"
    public static let prompt = "hoshi-translated-srt-v1"
    public struct Line: Sendable {
        public let cue: SubtitleCue
        public let translation: String
    }
    public struct InvalidFile: LocalizedError {
        public let reason: String
        public init(reason: String) { self.reason = reason }
        public var errorDescription: String? { "Could not import translations: \(reason) Use the cue numbers and timestamps from the matching Japanese subtitles." }
    }
    /// `exported` marks a file `render` wrote, as Book Sync stores them. Its numbers follow playback
    /// order, so a partial file that would also fit another order is not ambiguous.
    public static func parse(_ data: Data, source: SubtitleTrack, exported: Bool = false) throws -> [Line] {
        let track = try SharedCore.read(source.source, translation: data, imported: !exported)
        if let problem = track.problem { throw InvalidFile(reason: explain(problem)) }
        return zip(source.cues, track.cues ?? []).compactMap { cue, line in
            line.translation.map { Line(cue: cue, translation: $0) }
        }
    }
    private static func explain(_ problem: SharedCore.Problem) -> String {
        let cue = problem.cue.map(String.init) ?? ""
        return switch problem.reason {
        case "encoding", "unreadable": "Use UTF-8 encoding."
        case "empty": "The file is empty."
        case "size": "The file or one of its lines is too long."
        case "duplicate": "Cue \(cue) appears more than once."
        case "timing": "The timestamps for cue \(cue) do not match the Japanese subtitles."
        case "text": "Cue \(cue) has empty or malformed translation text."
        case "ambiguous": "Cue \(cue) fits more than one Japanese line with the same timestamps. Import the complete translation instead."
        default: "Every block needs a valid source cue number, a timing line, and translation text."
        }
    }
    public static func key(movieID: String, track: SubtitleTrack, cue: SubtitleCue) -> String {
        TranslationEntry.key(movieID: movieID, subtitleHash: track.fingerprint, cueID: cue.id, model: model, prompt: prompt)
    }
    /// Without translations this exports Japanese source text for an LLM. With a map it exports
    /// just the available translations, retaining original numbers even when some cues are absent.
    public static func render(source: SubtitleTrack, translations: [String: String]? = nil) -> String {
        SharedCore.write(zip(source.cues, source.lines).map { cue, line in
            var line = line
            line.translation = translations.map { $0[cue.id] } ?? cue.text
            return line
        }, translated: true)
    }
    public static func render(cues: [SubtitleCue]) -> String {
        SharedCore.write(cues.map { cue in
            var line = SharedCore.Cue(cue)
            line.translation = cue.text
            return line
        }, translated: true)
    }
    /// The translation template is plain text. The transferable Japanese file must
    /// also retain literal angle brackets, ampersands and WebVTT ruby boundaries.
    public static func japaneseSRT(source: SubtitleTrack) -> String {
        SharedCore.write(source.lines, translated: false)
    }
}
