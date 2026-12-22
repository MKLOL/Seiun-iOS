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
        guard var text = String(data: data, encoding: .utf8) else { throw InvalidFile(reason: "Use UTF-8 encoding.") }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw InvalidFile(reason: "The file is empty.") }
        let blocks = text.replacingOccurrences(of: #"\n(?:[ \t]*\n)+"#, with: "\n\n", options: .regularExpression).components(separatedBy: "\n\n").filter { !$0.isEmpty }
        // Hoshi's templates number cues in playback order. A translator working
        // from the original file can instead preserve file order or the file's own
        // numbers. Validate one numbering scheme for the whole import, including
        // partial translations.
        let shown = Set(source.cues.map(\.id))
        var fitting: [[Line]] = [], failure: Error?
        for numbering in [Dictionary(uniqueKeysWithValues: zip(1..., source.numberedCues))] + source.otherNumberings {
            do { fitting.append(try parse(blocks, cues: numbering, shown: shown)) }
            catch { failure = error }
        }
        guard let lines = fitting.first else { throw failure! }
        // Simultaneous lines share their timestamps, so a few of them can fit two schemes.
        // Attaching the text to the wrong line is worse than asking for the rest of the file.
        if !exported, let index = lines.indices.first(where: { index in fitting.contains { $0[index].cue.id != lines[index].cue.id } }) {
            throw InvalidFile(reason: "Cue \(blocks[index].prefix { $0 != "\n" }) fits more than one Japanese line with the same timestamps. Import the complete translation instead.")
        }
        let result = lines.filter { shown.contains($0.cue.id) }
        guard !result.isEmpty else { throw InvalidFile(reason: "The file is empty.") }
        return result
    }
    /// One entry per block, including those for cues the Japanese file holds but never shows.
    private static func parse(_ blocks: [String], cues: [Int: SubtitleCue], shown: Set<String>) throws -> [Line] {
        var seen = Set<Int>(), result: [Line] = []
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
            guard lines.count >= 2, let number = Int(lines[0]), let cue = cues[number] else {
                throw InvalidFile(reason: "Every block needs a valid source cue number, a timing line, and translation text.")
            }
            guard seen.insert(number).inserted else { throw InvalidFile(reason: "Cue \(number) appears more than once.") }
            guard lines[1] == timing(cue) else { throw InvalidFile(reason: "The timestamps for cue \(number) do not match the Japanese subtitles.") }
            let translation = lines.dropFirst(2).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            // A line that is never shown may be left blank; one without any text has nothing to translate.
            guard translation.isEmpty ? !shown.contains(cue.id) : !cue.text.isEmpty,
                  !translation.contains("-->"), !translation.contains("```") else {
                throw InvalidFile(reason: "Cue \(number) has empty or malformed translation text.")
            }
            result.append(Line(cue: cue, translation: translation))
        }
        return result
    }
    public static func key(movieID: String, track: SubtitleTrack, cue: SubtitleCue) -> String {
        TranslationEntry.key(movieID: movieID, subtitleHash: track.fingerprint, cueID: cue.id, model: model, prompt: prompt)
    }
    /// Without translations this exports Japanese source text for an LLM. With a map it exports
    /// just the available translations, retaining original numbers even when some cues are absent.
    public static func render(source: SubtitleTrack, translations: [String: String]? = nil) -> String {
        let shown = Set(source.cues.map(\.id))
        return render(zip(1..., source.numberedCues).filter { shown.contains($1.id) }, translations: translations)
    }
    public static func render(cues: [SubtitleCue]) -> String { render(Array(zip(1..., cues)), translations: nil) }
    private static func render(_ cues: [(Int, SubtitleCue)], translations: [String: String]?) -> String {
        cues.compactMap { number, cue -> String? in
            guard let text = translations.map({ $0[cue.id] }) ?? cue.text else { return nil }
            let body = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
            guard !body.isEmpty else { return nil }
            return "\(number)\n\(timing(cue))\n\(body)\n"
        }.joined(separator: "\n")
    }
    /// The translation template is plain text. The transferable Japanese file must
    /// also retain literal angle brackets, ampersands and WebVTT ruby boundaries.
    public static func japaneseSRT(source: SubtitleTrack) -> String {
        func escape(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        return source.cues.enumerated().map { number, line in
            let cue = line.withoutBlankLines
            let text = cue.text as NSString
            var cursor = 0
            var result = ""
            for ruby in cue.readings ?? [] {
                let length = ruby.surface.utf16.count
                guard ruby.offset >= cursor, ruby.offset <= text.length - length,
                      text.substring(with: NSRange(location: ruby.offset, length: length)) == ruby.surface else { continue }
                result += escape(text.substring(with: NSRange(location: cursor, length: ruby.offset - cursor)))
                result += "<ruby>\(escape(ruby.surface))<rt>\(escape(ruby.reading))</rt></ruby>"
                cursor = ruby.offset + length
            }
            result += escape(text.substring(from: cursor))
            return "\(number + 1)\n\(timing(cue))\n\(result)\n"
        }.joined(separator: "\n")
    }

    private static func timing(_ cue: SubtitleCue) -> String { "\(timestamp(cue.start)) --> \(timestamp(cue.end))" }
    private static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 36_000_000 else { return "invalid" }
        let ms = Int((seconds * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
}
