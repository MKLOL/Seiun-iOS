import Foundation
import CryptoKit

public enum ContentHash {
    public static func data(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    public static func text(_ text: String) -> String { data(Data(text.utf8)) }

    /// Versioned sample hash: bounded reads, independent of the filename or device path.
    public static func movie(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        var hasher = SHA256()
        hasher.update(data: Data("hoshi-video-v1:\(size):".utf8))
        let block: UInt64 = 1_048_576
        let offsets = Set([UInt64(0), size > block ? (size - block) / 2 : 0, size > block ? size - block : 0]).sorted()
        for offset in offsets {
            try handle.seek(toOffset: offset)
            hasher.update(data: Data("\(offset):".utf8))
            hasher.update(data: try handle.read(upToCount: Int(min(block, size - offset))) ?? Data())
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public struct SubtitleReading: Codable, Hashable, Sendable {
    public let offset: Int
    public let surface: String
    public let reading: String
    public init(offset: Int, surface: String, reading: String) { self.offset = offset; self.surface = surface; self.reading = reading }
}

public struct SubtitleCue: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let start: Double
    public let end: Double
    public let text: String
    public let readings: [SubtitleReading]?
    /// `identity` is the text the ID is made from, where that is not the text shown.
    public init(start: Double, end: Double, text: String, ordinal: Int = 0, readings: [SubtitleReading]? = nil, identity: String? = nil) {
        self.start = start; self.end = end; self.text = text; self.readings = readings
        id = ContentHash.text("\(ordinal)|\(start)|\(end)|\(identity ?? text)")
    }
    /// The line as an SRT file can hold it: there, a blank line would end the cue. Compare text and
    /// readings only; the copy does not keep the ID.
    public var withoutBlankLines: SubtitleCue {
        var kept = "", moved: [SubtitleReading] = [], start = 0
        for line in text.components(separatedBy: "\n") {
            let end = start + line.utf16.count
            if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !kept.isEmpty { kept += "\n" }
                let shift = kept.utf16.count - start
                moved += (readings ?? []).filter { (start..<end).contains($0.offset) }
                    .map { SubtitleReading(offset: $0.offset + shift, surface: $0.surface, reading: $0.reading) }
                kept += line
            }
            start = end + 1
        }
        return SubtitleCue(start: self.start, end: self.end, text: kept, readings: moved.isEmpty ? nil : moved)
    }
}

public enum SubtitleError: LocalizedError {
    case encoding, empty
    public var errorDescription: String? {
        switch self {
        case .encoding: "Could not read this subtitle encoding. Use UTF-8, UTF-16, or Shift-JIS."
        case .empty: "No readable timed subtitles found. Choose an SRT, ASS, SSA, or WebVTT file."
        }
    }
}

public struct SubtitleTrack: Sendable {
    public let fingerprint: String
    public let cues: [SubtitleCue]
    /// The lines a translated SRT counts, in playback order: `cues`, and any line holding nothing
    /// but positioning tags. Earlier versions showed those tags as text and numbered the line.
    let numberedCues: [SubtitleCue]
    private let maxEnds: [Double]
    /// How else a translated SRT may number these lines, besides playback order: by their order
    /// in the file, or by the file's own cue numbers. Kept only where that differs. Only the last
    /// can name a cue that is never shown because it has no text or no length.
    let otherNumberings: [[Int: SubtitleCue]]

    public init(data: Data, filename: String) throws {
        let text: String?
        if data.starts(with: [0xff, 0xfe]) { text = String(data: data, encoding: .utf16LittleEndian) }
        else if data.starts(with: [0xfe, 0xff]) { text = String(data: data, encoding: .utf16BigEndian) }
        else { text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .shiftJIS) }
        guard let text else { throw SubtitleError.encoding }
        let normalized = text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let parsed: [(number: Int?, cue: SubtitleCue)]
        var tagsOnly: Set<String> = []
        if ["ass", "ssa"].contains(URL(fileURLWithPath: filename).pathExtension.lowercased()) {
            parsed = Self.parseASS(normalized).map { (nil, $0) }
        } else { parsed = Self.parseSRT(normalized, tagsOnly: &tagsOnly) }
        let valid = parsed.map(\.cue).filter { $0.end > $0.start && !$0.text.isEmpty }
        numberedCues = valid.sorted {
            $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start
        }
        cues = tagsOnly.isEmpty ? numberedCues : numberedCues.filter { !tagsOnly.contains($0.id) }
        var others: [[Int: SubtitleCue]] = []
        if !valid.elementsEqual(numberedCues, by: { $0.id == $1.id }) {
            others.append(Dictionary(uniqueKeysWithValues: zip(1..., valid)))
        }
        // A file that starts at 0, or holds blank or zero-length cues, counts differently from
        // the lines shown here. Numbers that repeat or run backwards cannot identify a line.
        let numbers = parsed.compactMap(\.number)
        if numbers.count == parsed.count, zip(numbers, numbers.dropFirst()).allSatisfy(<),
           valid.count < parsed.count || numbers.first != 1 || numbers.last != numbers.count {
            others.append(Dictionary(uniqueKeysWithValues: zip(numbers, parsed.map(\.cue))))
        }
        otherNumberings = others
        guard !cues.isEmpty else { throw SubtitleError.empty }
        fingerprint = ContentHash.text(normalized)
        var maximum = 0.0
        maxEnds = cues.map { maximum = max(maximum, $0.end); return maximum }
    }

    /// Positive delay means subtitles appear later: effective subtitle time = video - delay.
    public func active(at videoTime: Double, delay: Double = 0, keepLast: Bool = false) -> [SubtitleCue] {
        guard videoTime.isFinite, delay.isFinite else { return [] }
        let time = videoTime - delay
        var low = 0, high = cues.count
        while low < high {
            let middle = (low + high) / 2
            if cues[middle].start <= time { low = middle + 1 } else { high = middle }
        }
        var index = low - 1, found: [SubtitleCue] = []
        while index >= 0 && maxEnds[index] > time {
            if cues[index].end > time { found.append(cues[index]) }
            index -= 1
        }
        // Fill only genuine gaps. Original overlapping cues retain their original lifetime;
        // keep the last ones to disappear, rather than resurrecting a shorter overlapping cue.
        if keepLast, found.isEmpty, low > 0 {
            let lastEnd = maxEnds[low - 1]
            index = low - 1
            while index >= 0 && maxEnds[index] == lastEnd {
                if cues[index].end == lastEnd { found.append(cues[index]) }
                index -= 1
            }
        }
        return found.reversed()
    }

    /// Step before the latest started subtitle while it is active; in a gap, replay
    /// that last subtitle. Cues sharing a start are one navigation boundary.
    public func previousPlaybackCue(at videoTime: Double, delay: Double = 0) -> SubtitleCue? {
        guard videoTime.isFinite, delay.isFinite else { return nil }
        let time = videoTime - delay
        guard time.isFinite else { return nil }
        var low = 0, high = cues.count
        while low < high {
            let middle = (low + high) / 2
            // VLC truncates seeks to milliseconds. Include that rounding window so
            // another press at the requested start cannot skip an overlapping cue.
            if cues[middle].start + delay <= videoTime + 0.001 { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let latest = cues[low - 1]
        if latest.end <= time { return latest }
        var previous = low - 2
        while previous >= 0 && cues[previous].start == latest.start { previous -= 1 }
        return previous >= 0 ? cues[previous] : nil
    }

    public static func seconds(_ value: String) -> Double? {
        let parts = value.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard (2...3).contains(parts.count), let seconds = Double(parts.last!), seconds >= 0, seconds < 60,
              let minutes = Double(parts[parts.count - 2]), minutes >= 0, minutes < 60 else { return nil }
        let hours = parts.count == 3 ? Double(parts[0]) : 0
        guard let hours, hours.isFinite, hours >= 0, hours <= 9999 else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }

    private static func stripMarkup(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
    }
    private static func clean(_ text: String) -> String { stripMarkup(text).trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Keep WebVTT ruby boundaries as metadata, including mixed bases such as 食べ物.
    /// Readings never become duplicate visible characters or alter the exported Japanese text.
    private static func cueText(_ input: String) -> (text: String, readings: [SubtitleReading]?) {
        let source = input.replacingOccurrences(of: "(?is)<rp\\b[^>]*>.*?</rp>", with: "", options: .regularExpression) as NSString
        let ruby = try! NSRegularExpression(pattern: "(?is)<ruby\\b[^>]*>(.*?)</ruby>")
        let pair = try! NSRegularExpression(pattern: "(?is)(.*?)<rt\\b[^>]*>(.*?)</rt>")
        var text = "", annotations: [SubtitleReading] = [], cursor = 0
        for match in ruby.matches(in: source as String, range: NSRange(location: 0, length: source.length)) {
            text += stripMarkup(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            let body = source.substring(with: match.range(at: 1)) as NSString
            var end = 0
            for part in pair.matches(in: body as String, range: NSRange(location: 0, length: body.length)) {
                let base = stripMarkup(body.substring(with: part.range(at: 1)))
                let reading = clean(body.substring(with: part.range(at: 2)))
                if !base.isEmpty && !reading.isEmpty { annotations.append(SubtitleReading(offset: text.utf16.count, surface: base, reading: reading)) }
                text += base; end = NSMaxRange(part.range)
            }
            text += stripMarkup(body.substring(from: end))
            cursor = NSMaxRange(match.range)
        }
        text += stripMarkup(source.substring(from: cursor))
        let leading = text.prefix { $0.isWhitespace }.utf16.count
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        annotations = annotations.compactMap { value in
            let offset = value.offset - leading
            guard offset >= 0, offset + value.surface.utf16.count <= trimmed.utf16.count else { return nil }
            return SubtitleReading(offset: offset, surface: value.surface, reading: value.reading)
        }
        return (trimmed, annotations.isEmpty ? nil : annotations)
    }

    /// ASS positioning such as `{\an8}` that converters leave in SRT text, and WebVTT's names for
    /// the invisible direction marks.
    private static let positioning = #"\{\\[^}\n]*\}|&(?:lrm|rlm);"#

    /// `tagsOnly` receives the IDs of lines with nothing to show; those keep their tags as text.
    private static func parseSRT(_ text: String, tagsOnly: inout Set<String>) -> [(number: Int?, cue: SubtitleCue)] {
        let lines = text.components(separatedBy: "\n")
        var result: [(number: Int?, cue: SubtitleCue)] = [], index = 0
        while index < lines.count {
            let line = lines[index]
            guard line.contains("-->") else { index += 1; continue }
            let timing = line.components(separatedBy: "-->")
            guard timing.count == 2, let start = seconds(timing[0]),
                  let endToken = timing[1].split(whereSeparator: { $0.isWhitespace }).first,
                  let end = seconds(String(endToken)) else { index += 1; continue }
            let number = index > 0 ? Int(lines[index - 1].trimmingCharacters(in: .whitespaces)) : nil
            index += 1
            var body: [String] = []
            while index < lines.count && !lines[index].trimmingCharacters(in: .whitespaces).isEmpty && !lines[index].contains("-->") {
                // Tolerate missing blank lines between numeric SRT cue identifiers.
                if index + 1 < lines.count && lines[index + 1].contains("-->") && Int(lines[index]) != nil { break }
                body.append(lines[index]); index += 1
            }
            let tagged = body.joined(separator: "\n")
            let plain = tagged.replacingOccurrences(of: positioning, with: "", options: .regularExpression)
            let parsed = cueText(plain)
            // Saved translations are keyed by an ID made when the tags were still part of the text.
            let identity = plain == tagged ? parsed.text : cueText(tagged).text
            let cue = SubtitleCue(start: start, end: end, text: parsed.text.isEmpty ? identity : parsed.text,
                                  ordinal: result.count, readings: parsed.readings, identity: identity)
            if parsed.text.isEmpty { tagsOnly.insert(cue.id) }
            result.append((number, cue))
        }
        return result
    }

    private static func parseASS(_ text: String) -> [SubtitleCue] {
        var fields = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        var events = false, result: [SubtitleCue] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { events = line.lowercased() == "[events]"; continue }
            guard events else { continue }
            if line.lowercased().hasPrefix("format:") {
                fields = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            }
            guard line.lowercased().hasPrefix("dialogue:"), let startIndex = fields.firstIndex(of: "start"),
                  let endIndex = fields.firstIndex(of: "end"), let textIndex = fields.firstIndex(of: "text") else { continue }
            let values = line.dropFirst(9).split(separator: ",", maxSplits: fields.count - 1, omittingEmptySubsequences: false).map(String.init)
            guard values.count == fields.count, let start = seconds(values[startIndex]), let end = seconds(values[endIndex]) else { continue }
            let body = values[textIndex]
            if body.range(of: #"\{[^}]*\\p[1-9]"#, options: .regularExpression) != nil { continue }
            let stripped = body.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\h", with: " ")
            result.append(SubtitleCue(start: start, end: end, text: stripped.trimmingCharacters(in: .whitespacesAndNewlines), ordinal: result.count))
        }
        return result
    }
}
