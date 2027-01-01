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
        let lines: [SharedCore.Text]? = try? SharedCore.call("subtitles.without-blank-lines", [SharedCore.Cue(self)])
        guard let line = lines?.first else { return self }
        return SubtitleCue(start: start, end: end, text: line.text, readings: line.readings.isEmpty ? nil : line.readings)
    }
}

public enum SubtitleError: LocalizedError {
    case encoding, empty, size
    public var errorDescription: String? {
        switch self {
        case .encoding: "Could not read this subtitle encoding. Use UTF-8, UTF-16, or Shift-JIS."
        case .empty: "No readable timed subtitles found. Choose an SRT, ASS, SSA, or WebVTT file."
        case .size: "This subtitle file is too large, or one of its lines is."
        }
    }
}

/// The shared core reads the file, with the same rules and cases as Android.
public struct SubtitleTrack: Sendable {
    public let fingerprint: String
    public let cues: [SubtitleCue]
    public let intro: SubtitleIntro?
    /// What the shared core said about each line of `cues`: its exact times and its number in a translated SRT.
    let lines: [SharedCore.Cue]
    /// Kept to match a translated file against it.
    let source: SharedCore.File
    private let maxEnds: [Double]

    public init(data: Data, filename: String) throws {
        source = SharedCore.File(name: filename, base64: data)
        let track = try SharedCore.read(source)
        switch track.problem?.reason {
        case nil: break
        case "empty": throw SubtitleError.empty
        case "size": throw SubtitleError.size
        default: throw SubtitleError.encoding
        }
        lines = track.cues ?? []
        cues = lines.map(\.cue)
        intro = SubtitleIntro(cues: cues)
        fingerprint = Self.fingerprint(data)
        var maximum = 0.0
        maxEnds = cues.map { maximum = max(maximum, $0.end); return maximum }
    }

    /// Names the saved copy and its translations. It must never change for a file someone already uses.
    public static func fingerprint(_ data: Data) -> String {
        let text: String?
        if data.starts(with: [0xff, 0xfe]) { text = String(data: data, encoding: .utf16LittleEndian) }
        else if data.starts(with: [0xfe, 0xff]) { text = String(data: data, encoding: .utf16BigEndian) }
        else { text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .shiftJIS) }
        guard let text else { return ContentHash.data(data) }
        return ContentHash.text(text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"))
    }

    /// Positive delay means subtitles appear later. Resolve floating point
    /// noise at exact millisecond boundaries without rounding a real early
    /// sample forward. Display, history and study counts share this clock.
    public static func subtitleTime(at videoTime: Double, delay: Double) -> Double {
        let time = videoTime - delay
        let nearest = (time * 1_000).rounded() / 1_000
        guard abs(time - nearest) <= max(1e-9, time.ulp * 2) else { return time }
        // A parsed cue can itself be one representable value above the
        // nearest millisecond. Keep its timestamp and persisted ID unchanged.
        return nearest.nextUp.nextUp
    }

    /// The history boundary also includes short lines that ended under a longer sign.
    public func startedCueCount(at videoTime: Double, delay: Double = 0) -> Int {
        guard videoTime.isFinite, delay.isFinite else { return 0 }
        return startedCueCount(through: Self.subtitleTime(at: videoTime, delay: delay))
    }

    private func startedCueCount(through time: Double) -> Int {
        var low = 0, high = cues.count
        while low < high {
            let middle = (low + high) / 2
            if cues[middle].start <= time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// A display limit keeps the newest matching cues in playback order, including
    /// ties when filling a gap. Other consumers can still retrieve the full set.
    public func active(at videoTime: Double, delay: Double = 0, keepLast: Bool = false,
                       limit: Int = .max) -> [SubtitleCue] {
        guard videoTime.isFinite, delay.isFinite, limit > 0 else { return [] }
        let time = Self.subtitleTime(at: videoTime, delay: delay)
        let low = startedCueCount(through: time)
        var index = low - 1, found: [SubtitleCue] = []
        while index >= 0, found.count < limit, maxEnds[index] > time {
            if cues[index].end > time { found.append(cues[index]) }
            index -= 1
        }
        // Fill only genuine gaps. Original overlapping cues retain their original lifetime;
        // keep the last ones to disappear, rather than resurrecting a shorter overlapping cue.
        if keepLast, found.isEmpty, low > 0 {
            let lastEnd = maxEnds[low - 1]
            index = low - 1
            while index >= 0, found.count < limit, maxEnds[index] == lastEnd {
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
        let time = Self.subtitleTime(at: videoTime, delay: delay)
        guard time.isFinite else { return nil }
        var low = 0, high = cues.count
        while low < high {
            let middle = (low + high) / 2
            // A previously saved seek may be truncated to milliseconds. Include that rounding window so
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
}
