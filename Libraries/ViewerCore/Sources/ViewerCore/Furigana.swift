import Foundation
import CoreFoundation

public struct RubyToken: Equatable, Sendable {
    public var surface: String
    public var reading: String?
    public var offset: Int
    /// Only inferred readings may be realigned; supplied ruby retains its authored boundary.
    public var isAutomaticReading: Bool
    public init(surface: String, reading: String?, offset: Int, isAutomaticReading: Bool = false) {
        self.surface = surface; self.reading = reading; self.offset = offset
        self.isAutomaticReading = isAutomaticReading
    }
}

/// Prepare a track's readings away from playback/UI work. A seek before preparation finishes
/// still gets complete tokens synchronously; preparation is only a performance optimization.
@MainActor public final class PreparedFurigana {
    private var generation = 0
    private var cache: [SubtitleCue: [RubyToken]] = [:]
    var count: Int { cache.count }
    public init() {}
    public func clear() { generation += 1; cache.removeAll() }
    public func tokens(for cue: SubtitleCue) -> [RubyToken] {
        if let tokens = cache[cue] { return tokens }
        let tokens = Furigana.tokens(cue.text, readings: cue.readings ?? [])
        cache[cue] = tokens
        return tokens
    }
    public func prepare(_ cues: [SubtitleCue]) async {
        guard !Task.isCancelled else { return }
        generation += 1
        let started = generation
        let worker = Task.detached(priority: .utility) { () -> [SubtitleCue: [RubyToken]]? in
            var result: [SubtitleCue: [RubyToken]] = [:]
            for cue in cues {
                guard !Task.isCancelled else { return nil }
                result[cue] = Furigana.tokens(cue.text, readings: cue.readings ?? [])
            }
            return result
        }
        let prepared = await withTaskCancellationHandler {
            await worker.value
        } onCancel: { worker.cancel() }
        guard !Task.isCancelled, generation == started, let prepared else { return }
        cache = prepared
    }
}

public enum Furigana {
    /// CJK ideographs including Extension A/B+ and compatibility forms, plus 々〆ヵヶ.
    static let kanji = #"一-龯\x{3400}-\x{4DBF}\x{F900}-\x{FAFF}\x{20000}-\x{2FFFF}々〆ヵヶ"#
    /// Inline readings such as 漢字(かんじ), 円谷光彦(つぶらや みつひこ), or a bare （ね）, removed before dictionary lookup.
    public static let inlineReadingPattern = #"[(（][ぁ-ゖァ-ヺー]+(?:[ 　][ぁ-ゖァ-ヺー]+)*[)）]"#
    private static let inlineReadingRegex = try! NSRegularExpression(pattern: inlineReadingPattern)
    private static let inlineKanjiReadingRegex = try! NSRegularExpression(pattern: "([\(kanji)]+)[(（]([ぁ-ゖァ-ヺー]+(?:[ 　][ぁ-ゖァ-ヺー]+)*)[)）]")
    private static let honorificCompounds = ["お父さん": "おとうさん", "お母さん": "おかあさん", "お兄さん": "おにいさん", "お姉さん": "おねえさん", "お祖父さん": "おじいさん", "お祖母さん": "おばあさん", "お父様": "おとうさま", "お母様": "おかあさま", "お兄ちゃん": "おにいちゃん", "お姉ちゃん": "おねえちゃん"]
    private static let honorificCompoundsRegex = try! NSRegularExpression(
        pattern: honorificCompounds.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern).joined(separator: "|")
    )
    private static let kanjiRegex = try! NSRegularExpression(pattern: "[\(kanji)]")
    private static let segmentSplitRegex = try! NSRegularExpression(pattern: "[\(kanji)]+|[ぁ-ゖァ-ヺー]+")
    private static let kanjiOnlyRegex = try! NSRegularExpression(pattern: "^[\(kanji)]+$")
    private static let readingSpaceRegex = try! NSRegularExpression(pattern: "[ 　]")

    public static func stripInlineReadings(_ text: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return inlineReadingRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }
    /// Map a match length measured on the stripped text back onto the original UTF-16 extent,
    /// so highlighting covers the same visible characters the dictionary matched.
    public static func originalExtent(matchedUTF16 length: Int, in suffix: String) -> Int {
        let string = suffix as NSString
        var remaining = max(0, length), cursor = 0
        for match in inlineReadingRegex.matches(in: suffix, range: NSRange(location: 0, length: string.length)) {
            let plain = match.range.location - cursor
            if plain >= remaining { break }
            remaining -= plain
            cursor = NSMaxRange(match.range)
        }
        return min(string.length, cursor + remaining)
    }
    /// Imported readings use UTF-16 offsets. Check bounds before adding, and keep
    /// only nonoverlapping spans that identify complete characters in the source.
    public static func validReadings(_ readings: [SubtitleReading], in input: String) -> [SubtitleReading] {
        let count = input.utf16.count
        var cursor = 0
        return readings.sorted { $0.offset < $1.offset }.filter { annotation in
            let start = annotation.offset, length = annotation.surface.utf16.count
            guard start >= cursor, length > 0, start <= count, length <= count - start,
                  let range = Range(NSRange(location: start, length: length), in: input),
                  range.lowerBound.samePosition(in: input) != nil,
                  range.upperBound.samePosition(in: input) != nil,
                  input[range] == annotation.surface else { return false }
            cursor = start + length
            return true
        }
    }

    public static func tokens(_ input: String, readings: [SubtitleReading] = []) -> [RubyToken] {
        let string = input as NSString
        if !readings.isEmpty {
            var result: [RubyToken] = [], cursor = 0
            for annotation in validReadings(readings, in: input) {
                let start = annotation.offset, length = annotation.surface.utf16.count
                if start > cursor { result += tokens(string.substring(with: NSRange(location: cursor, length: start - cursor))).map { RubyToken(surface: $0.surface, reading: $0.reading, offset: $0.offset + cursor, isAutomaticReading: $0.isAutomaticReading) } }
                result.append(RubyToken(surface: annotation.surface, reading: annotation.reading, offset: start)); cursor = start + length
            }
            if cursor < string.length { result += tokens(string.substring(from: cursor)).map { RubyToken(surface: $0.surface, reading: $0.reading, offset: $0.offset + cursor, isAutomaticReading: $0.isAutomaticReading) } }
            return result
        }
        let matches = inlineKanjiReadingRegex.matches(in: input, range: NSRange(location: 0, length: string.length))
        var output: [RubyToken] = [], cursor = 0
        for match in matches {
            if match.range.location > cursor {
                output += tokenize(string.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), base: cursor)
            }
            // A spaced reading such as つぶらや みつひこ annotates the whole name as one ruby.
            let rawReading = string.substring(with: match.range(at: 2))
            let reading = readingSpaceRegex.stringByReplacingMatches(in: rawReading, range: NSRange(location: 0, length: (rawReading as NSString).length), withTemplate: "")
            output.append(RubyToken(surface: string.substring(with: match.range(at: 1)), reading: reading, offset: match.range.location))
            cursor = NSMaxRange(match.range)
        }
        if cursor < string.length { output += tokenize(string.substring(from: cursor), base: cursor) }
        return output
    }
    private static func tokenize(_ input: String, base: Int) -> [RubyToken] {
        // The system tokenizer splits these familiar honorific compounds into お/父/さん and
        // supplies the standalone reading ちち. Preserve the full expression's reading.
        let source = input as NSString
        let matches = honorificCompoundsRegex.matches(in: input, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return systemTokens(input, base: base) }
        var tokens: [RubyToken] = [], cursor = 0
        for match in matches {
            if match.range.location > cursor { tokens += systemTokens(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), base: base + cursor) }
            let surface = source.substring(with: match.range)
            tokens.append(RubyToken(surface: surface, reading: honorificCompounds[surface], offset: base + match.range.location, isAutomaticReading: true))
            cursor = NSMaxRange(match.range)
        }
        if cursor < source.length { tokens += systemTokens(source.substring(from: cursor), base: base + cursor) }
        return tokens
    }
    private static func systemTokens(_ input: String, base: Int) -> [RubyToken] {
        let string = input as NSString
        guard let tokenizer = CFStringTokenizerCreate(nil, string, CFRange(location: 0, length: string.length), kCFStringTokenizerUnitWord, CFLocaleCreate(nil, CFLocaleIdentifier(rawValue: "ja_JP" as CFString))) else {
            return [RubyToken(surface: input, reading: nil, offset: base)]
        }
        var output: [RubyToken] = [], cursor = 0
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let cfRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let range = NSRange(location: cfRange.location, length: cfRange.length)
            if range.location > cursor { output.append(RubyToken(surface: string.substring(with: NSRange(location: cursor, length: range.location - cursor)), reading: nil, offset: base + cursor)) }
            let surface = string.substring(with: range)
            let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String
            let hasKanji = kanjiRegex.firstMatch(in: surface, range: NSRange(location: 0, length: (surface as NSString).length)) != nil
            let reading: String?
            if surface == "私" {
                // Apple's tokenizer defaults to the formal わたくし even in casual speech.
                // Only change the standalone pronoun, preserving 私立, 私物 and authored ruby.
                let end = NSMaxRange(range)
                let rest = NSRange(location: end, length: string.length - end)
                let formal = string.range(of: "ども", options: .anchored, range: rest).location != NSNotFound ||
                    string.range(of: "共", options: .anchored, range: rest).location != NSNotFound
                reading = formal ? "わたくし" : "わたし"
            } else {
                reading = hasKanji ? latin?.applyingTransform(.latinToHiragana, reverse: false)?.replacingOccurrences(of: " ", with: "") : nil
            }
            output.append(RubyToken(surface: surface, reading: reading, offset: base + range.location, isAutomaticReading: true))
            cursor = NSMaxRange(range)
        }
        if cursor < string.length { output.append(RubyToken(surface: string.substring(from: cursor), reading: nil, offset: base + cursor)) }
        return output
    }
    /// Split an inferred word's ruby for rendering, without changing tokenizer word counts
    /// or the outer dictionary tap target. Kana in the surface anchors the reading. If more
    /// than one alignment fits (or none does), retain the complete reading rather than guess.
    public static func displaySegments(for token: RubyToken) -> [RubyToken] {
        guard token.isAutomaticReading, let reading = token.reading,
              token.surface.count <= 128, reading.count <= 128 else { return [token] }
        let source = token.surface as NSString
        let matches = segmentSplitRegex.matches(in: token.surface, range: NSRange(location: 0, length: source.length))
        let surfaces = matches.map { source.substring(with: $0.range) }
        guard surfaces.joined() == token.surface, surfaces.count > 1 else { return [token] }
        func kana(_ value: String) -> [Character] {
            Array(value.applyingTransform(.hiraganaToKatakana, reverse: true) ?? value)
        }
        let sounds = kana(reading)
        let anchors: [[Character]?] = surfaces.map {
            kanjiOnlyRegex.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil ? nil : kana($0)
        }
        // Memoize suffixes and retain at most two solutions: only uniqueness matters.
        var memo: [Int: [[String]]] = [:]
        func align(_ part: Int, _ start: Int) -> [[String]] {
            if part == surfaces.count { return start == sounds.count ? [[]] : [] }
            let key = part * (sounds.count + 1) + start
            if let cached = memo[key] { return cached }
            var results: [[String]] = []
            if let anchor = anchors[part] {
                let end = start + anchor.count
                if end <= sounds.count, Array(sounds[start..<end]) == anchor {
                    results = align(part + 1, end).map { [String(sounds[start..<end])] + $0 }
                }
            } else if start < sounds.count {
                for end in (start + 1)...sounds.count {
                    for rest in align(part + 1, end) {
                        results.append([String(sounds[start..<end])] + rest)
                        if results.count == 2 { break }
                    }
                    if results.count == 2 { break }
                }
            }
            memo[key] = results
            return results
        }
        let solutions = align(0, 0)
        guard solutions.count == 1 else { return [token] }
        return surfaces.indices.map { index in
            RubyToken(surface: surfaces[index], reading: anchors[index] == nil ? solutions[0][index] : nil,
                      offset: token.offset + matches[index].range.location)
        }
    }
    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
    /// Interactive subtitle bases carry individual UTF-16 offsets. Exported Anki
    /// ruby stays free of these private tap targets.
    public static func html(_ tokens: [RubyToken], showReadings: Bool, interactive: Bool = false,
                            canStartLookup: (String) -> Bool = { _ in true }) -> String {
        tokens.map { token in
            let content = displaySegments(for: token).map { part in
                let surface: String
                if interactive {
                    var offset = part.offset
                    surface = part.surface.map { character in
                        let value = String(character)
                        defer { offset += value.utf16.count }
                        let skip = canStartLookup(value) ? "" : " data-skip"
                        return "<span data-char=\"\(offset)\"\(skip)>\(escape(value))</span>"
                    }.joined()
                } else {
                    surface = escape(part.surface)
                }
                return showReadings && part.reading != nil ? "<ruby>\(surface)<rt>\(escape(part.reading!))</rt></ruby>" : surface
            }.joined()
            return "<span data-offset=\"\(token.offset)\">\(content)</span>"
        }.joined()
    }

    /// An initial click anywhere in a token still looks up the complete word.
    /// If a confirmed dictionary match ends inside it, the remaining characters
    /// become a separate tap target for the lifetime of this cue.
    public static let subtitleTapScript = """
    let selectionRequest = 0;
    document.addEventListener('click', event => {
        const token = event.target.closest('[data-offset]');
        if (!token) { webkit.messageHandlers.backgroundTap.postMessage({}); return; }
        const base = event.target.closest('[data-char]') ?? event.target.closest('ruby')?.querySelector('[data-char]');
        // Ignore separators before advancing the request. A pending definition
        // or a refreshed card must still be able to highlight the previous word.
        if (base?.hasAttribute('data-skip')) return;
        const hit = Number(base?.dataset.char ?? token.dataset.offset);
        let offset;
        for (const start of token.querySelectorAll('[data-char]')) {
            const position = Number(start.dataset.char);
            if (position > hit) break;
            // A match can end just before the comma in a single token like
            // 1,000. Start the remainder on its first searchable character.
            if (start.hasAttribute('data-cut')) offset = undefined;
            if (offset === undefined && !start.hasAttribute('data-skip')) offset = position;
        }
        if (offset === undefined) return;
        const r = (base ?? token).getBoundingClientRect();
        webkit.messageHandlers.lookup.postMessage({request: ++selectionRequest, offset,
            x: r.x, y: r.y, width: r.width, height: r.height});
    });
    window.clearSubtitleSelection = request => {
        // A new tap may already be in WebKit's queue when SwiftUI dismisses the old card.
        if (request !== selectionRequest) return false;
        ++selectionRequest;
        document.querySelectorAll('#subtitle .selected').forEach(base => base.classList.remove('selected'));
        window.paintSubtitleSelection?.();
        return true;
    };
    window.highlightMatchedWord = (request, offset, end) => {
        if (request !== selectionRequest) return false;
        let previousSelected = false;
        for (const base of document.querySelectorAll('#subtitle [data-char]')) {
            const position = Number(base.dataset.char);
            const selected = position >= offset && position < end;
            base.classList.toggle('selected', selected);
            if (previousSelected && !selected && position > Number(base.closest('[data-offset]').dataset.offset)) {
                base.dataset.cut = '';
            } else if (selected && position > offset) {
                delete base.dataset.cut;
            }
            previousSelected = selected;
        }
        window.paintSubtitleSelection?.();
        return true;
    };
    """
}
