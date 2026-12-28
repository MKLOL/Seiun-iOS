import Foundation
import NaturalLanguage

/// One piece of recognised speech and when it was said. Apple's Japanese transcriber reports
/// one of these per character, punctuation included.
nonisolated struct TimedSpeechToken: Equatable, Sendable {
    var text: String
    var start: Double
    var end: Double
}

/// Turns a stream of timed characters into transcript lines a reader can follow: one sentence
/// per line where the recogniser punctuated, and a new line wherever the speaker paused.
nonisolated enum SpeechLineSegmenter {
    /// Silence long enough to mean the speaker stopped, even without punctuation.
    static let pauseSeconds = 1.2
    /// From this length a comma may end the line, so run-on speech still wraps at a breath.
    static let softCharacterLimit = 48
    /// A line never grows past this, punctuated or not.
    static let hardCharacterLimit = 90

    private static let terminators: Set<Character> = ["。", "！", "？", "!", "?", "…", "．"]
    private static let commas: Set<Character> = ["、", "，", ","]
    /// Closing marks belong to the sentence they close.
    private static let closers: Set<Character> = ["」", "』", "）", ")", "】", "”", "’", "〉", "》"]

    /// Disambiguate Japanese homophones only when the speaker identifies the
    /// app. A standalone 声運, 青雲 or 疲れる can be perfectly intentional.
    private static func appSpelling(_ text: String) -> String {
        guard text.contains("アプリ") else { return text }
        // Require a complete product name. Never shorten a longer quoted title.
        let name = #"(?:声運|せいうん|セイウン)"#
        let named = text.replacingOccurrences(
            of: #"(アプリ[、\s]*)(?:「\#(name)」|『\#(name)』|\#(name)(?=へようこそ|[、。！？\s]|$))"#,
            with: "$1「星雲」", options: .regularExpression)
        guard named.contains("星雲") else { return named }
        return named.replacingOccurrences(
            of: #"(語にどっぷり)疲れる(?=アプリ[、\s]*[「『]?星雲)"#,
            with: "$1浸かれる", options: .regularExpression)
    }

    static func lines(from tokens: [TimedSpeechToken], pauses: [Range<Double>] = []) -> [PodcastTranscriptLine] {
        segment(tokens, pauses: pauses, video: false)
    }

    static func videoLines(from tokens: [TimedSpeechToken], pauses: [Range<Double>] = []) -> [PodcastTranscriptLine] {
        segment(tokens, pauses: pauses, video: true)
    }

    private static func segment(_ tokens: [TimedSpeechToken], pauses: [Range<Double>], video: Bool) -> [PodcastTranscriptLine] {
        var lines: [PodcastTranscriptLine] = []
        var current: [TimedSpeechToken] = []
        var characters = 0

        func append(_ pieces: ArraySlice<TimedSpeechToken>) {
            let text = pieces.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let first = pieces.first else { return }
            let end = pieces.map(\.end).max() ?? first.end
            // Punctuation the recogniser placed after a pause closes the line before it.
            if !lines.isEmpty, text.allSatisfy({ terminators.contains($0) || commas.contains($0) || closers.contains($0) }) {
                lines[lines.count - 1].text += text
                lines[lines.count - 1].end = max(lines[lines.count - 1].end, end)
                return
            }
            let start = max(first.start, lines.last?.start ?? 0)
            lines.append(PodcastTranscriptLine(start: start, end: max(start, end), text: appSpelling(text), english: nil))
        }

        func flush() {
            append(current[...])
            current = []
            characters = 0
        }

        let usable = tokens.filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && !$0.text.isEmpty }
        var quiet = pauses[...]
        for (index, original) in usable.enumerated() {
            var token = original
            while let gap = quiet.first, gap.upperBound <= token.start { quiet.removeFirst() }
            // Only shorten the leading silence inside a timed character. Keep a
            // small lead for consonants and never move a token beyond its end.
            if let gap = quiet.first, gap.contains(token.start), gap.upperBound < token.end,
               gap.upperBound - token.start <= pauseSeconds,
               token.text.contains(where: { $0.isLetter || $0.isNumber }) {
                token.start = max(token.start, gap.upperBound - 0.06)
                if let last = current.last, token.start - last.end >= 0.6 { flush() }
            }
            if let last = current.last, token.start - last.end >= pauseSeconds { flush() }
            current.append(token)
            characters += token.text.count
            // Wait for both sides of a potential break. A fixed chop at the
            // limit leaves just the last few characters in a separate caption.
            if video, characters > 36 || (characters >= 14 && token.end - current[0].start > 7),
               let cut = videoBreak(in: current, characters: characters) {
                append(current[..<cut])
                current.removeFirst(cut)
                characters = current.reduce(0) { $0 + $1.text.count }
            }
            guard let final = token.text.last(where: { !$0.isWhitespace }) else { continue }
            let next = index + 1 < usable.count ? usable[index + 1].text.first(where: { !$0.isWhitespace }) : nil
            let nextContinues = next.map { closers.contains($0) || terminators.contains($0) } ?? false
            if (terminators.contains(final) || closers.contains(final) && endsSentence(current)) && !nextContinues { flush() }
            else if !video, characters >= softCharacterLimit, commas.contains(final) { flush() }
            else if characters >= hardCharacterLimit { flush() }
        }
        flush()
        return lines
    }

    /// Use only real timestamps. A recognizer run can hold a whole word or
    /// phrase. Never invent per-character times inside one of those runs.
    private static func videoBreak(in tokens: [TimedSpeechToken], characters: Int) -> Int? {
        guard tokens.count > 1 else { return nil }
        let text = tokens.map(\.text).joined()
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.japanese)
        tokenizer.string = text
        let words = Set(tokenizer.tokens(for: text.startIndex..<text.endIndex).map { $0.upperBound.utf16Offset(in: text) })
        let target = min(23, characters / 2 + 3)
        var length = 0, offset = 0
        var prefixEnd = tokens[0].end
        var best: Int?
        var bestScore = Int.min
        for i in 1..<tokens.count {
            let left = tokens[i - 1], right = tokens[i]
            // The recognizer may overlap two timed runs. The caption ends
            // at the latest timestamp of the entire prefix, not just its tail.
            prefixEnd = max(prefixEnd, left.end)
            length += left.text.count
            offset += left.text.utf16.count
            guard length >= 6, length <= 36, characters - length >= 6,
                  right.start > tokens[0].start, right.start >= prefixEnd,
                  let previous = left.text.last, let next = right.text.first,
                  !terminators.contains(next), !commas.contains(next), !closers.contains(next) else { continue }
            var score = -abs(length - target)
            if words.contains(offset) || previous.isWhitespace { score += 16 }
            if commas.contains(previous) { score += 36 }
            if right.start - prefixEnd >= 0.3 { score += 32 }
            if score > bestScore { bestScore = score; best = i }
        }
        return best
    }

    /// 「…。」 ends its sentence at the bracket, not at the full stop inside it.
    private static func endsSentence(_ tokens: [TimedSpeechToken]) -> Bool {
        let text = tokens.map(\.text).joined()
        guard let mark = text.last(where: { !$0.isWhitespace && !closers.contains($0) }) else { return false }
        return terminators.contains(mark)
    }
}
