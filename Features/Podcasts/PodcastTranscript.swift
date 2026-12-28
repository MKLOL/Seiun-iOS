import Foundation
import ViewerCore

nonisolated struct PodcastTranscriptLine: Codable, Equatable, Sendable {
    var start: Double
    var end: Double
    var text: String
    var english: String?
    /// Narrator-supplied readings use UTF-16 offsets into the original tappable text.
    var readings: [SubtitleReading]?

    func rubyAnnotations() throws -> [RubyAnnotation] {
        let automatic = try JapaneseFurigana.annotations(for: text)
        guard let readings, !readings.isEmpty,
              text.utf16.count <= JapaneseFurigana.maximumUTF16Length else { return automatic }
        // Keep the original text intact so word taps and dictionary matches still align.
        let supplied = readings.filter {
            $0.reading.utf16.count <= 128 && $0.reading.range(of: #"^[ぁ-ゖゝ-ゟァ-ヺー]+$"#, options: .regularExpression) != nil
        }
        let authored = Furigana.validReadings(supplied, in: text).map {
            RubyAnnotation(start: $0.offset, length: $0.surface.utf16.count, reading: $0.reading)
        }
        guard !authored.isEmpty else { return automatic }
        var next = 0
        let remaining = automatic.filter { token in
            while next < authored.count, authored[next].start + authored[next].length <= token.start { next += 1 }
            return next == authored.count || token.start + token.length <= authored[next].start
        }
        return (remaining + authored).sorted { $0.start < $1.start }
    }
}

/// Times refer to the original recording, never to the generated lesson.
nonisolated struct PodcastTranscript: Codable, Equatable, Sendable {
    static let maximumBytes = PodcastAPI.maximumTranscriptBytes
    var version = 1
    var episode = ""
    var duration: Double = 0
    var lines: [PodcastTranscriptLine] = []

    init(version: Int = 1, episode: String = "", duration: Double = 0, lines: [PodcastTranscriptLine] = []) {
        self.version = version; self.episode = episode; self.duration = duration; self.lines = lines
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        episode = try c.decodeIfPresent(String.self, forKey: .episode) ?? ""
        duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        lines = try c.decodeIfPresent([PodcastTranscriptLine].self, forKey: .lines) ?? []
    }
    static func parse(data: Data, episodeID: String) -> Self? {
        guard data.count <= maximumBytes, PodcastRules.validID(episodeID),
              let value = try? PodcastRules.decoder().decode(Self.self, from: data) else { return nil }
        return value.validated(episodeID: episodeID)
    }
    func validated(episodeID: String) -> Self? {
        guard version == 1, episode == episodeID, duration.isFinite, duration >= 0 else { return nil }
        var copy = self
        copy.lines = lines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start
        }
        guard !copy.lines.isEmpty,
              !zip(copy.lines, copy.lines.dropFirst()).contains(where: { pair in pair.1.start < pair.0.start }) else { return nil }
        return copy
    }
    /// Keep the preceding line highlighted during pauses; repeated starts choose the last line.
    func line(at seconds: Double) -> Int? {
        Self.line(at: seconds, count: lines.count) { lines[$0].start }
    }
    /// The player can use the reader's lookup with only the times retained.
    static func line(at seconds: Double, count: Int, start: (Int) -> Double) -> Int? {
        guard seconds.isFinite else { return nil }
        var low = 0, high = count - 1
        var found: Int?
        while low <= high {
            let middle = (low + high) / 2
            if start(middle) <= seconds { found = middle; low = middle + 1 }
            else { high = middle - 1 }
        }
        return found
    }
}
