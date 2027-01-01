// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A conservative opening theme interval in the source subtitle timebase.
/// A pair of Japanese broadcast music captions brackets a gap of about 90 seconds.
/// Never infer a skip from silence, a lyric, or a time estimate alone.
public struct SubtitleIntro: Equatable, Sendable {
    public let start: Double
    public let end: Double
    private let followingSpeech: Double

    private static func marker(_ text: String, opening: Bool) -> Bool {
        guard text.utf8.count <= 64 else { return false }
        let symbols = String(text.unicodeScalars.filter {
            !$0.properties.isWhitespace && $0 != "\u{FE0F}" && $0 != "\u{FE0E}"
        })
        guard let note = opening ? symbols.first : symbols.last, "♪♫♬♩🎵🎶".contains(note) else { return false }
        let waves = opening ? symbols.dropFirst() : symbols.dropLast()
        return !waves.isEmpty && waves.allSatisfy { "～〜~".contains($0) }
    }

    /// The track parser supplies cues sorted by start. Even a single spoken line
    /// between the markers or overlapping either edge makes the candidate unsafe.
    init?(cues: [SubtitleCue]) {
        guard cues.count >= 3, let last = cues.last, last.end.isFinite else { return nil }
        var previousEnd = 0.0
        for i in 0..<(cues.count - 2) {
            let first = cues[i]
            guard first.start <= 480 else { return nil }
            defer { previousEnd = max(previousEnd, first.end) }
            guard previousEnd <= first.start, first.start >= 0,
                  first.end > first.start, first.end - first.start <= 15,
                  Self.marker(first.text, opening: true) else { continue }
            let close = cues[i + 1]
            guard close.start >= first.end, close.end > close.start, close.end - close.start <= 15,
                  (70...110).contains(close.end - first.start),
                  Self.marker(close.text, opening: false),
                  cues[i + 2].start >= close.end, last.end >= close.end + 60,
                  let next = cues[(i + 2)...].first(where: {
                      $0.text.contains(where: { $0.isLetter || $0.isNumber })
                  }) else { continue }
            followingSpeech = next.start
            start = first.start
            end = close.end
            return
        }
        return nil
    }

    /// Read the same adjusted clock as the live captions and convert back to
    /// media time once. The end is exclusive, including while holding a cue.
    public func target(at time: Double, delay: Double, duration: Double) -> Double? {
        guard time.isFinite, time >= 0, delay.isFinite, duration.isFinite, duration >= 180 else { return nil }
        let adjusted = SubtitleTrack.subtitleTime(at: time, delay: delay)
        let target = end + delay
        // Allow a slight negative offset when an episode begins with music.
        // A severely offset track must not offer a skip in the middle of a movie.
        guard adjusted >= start, adjusted < end, target > time,
              (-2...min(480, duration * 0.4)).contains(start + delay),
              target + 60 <= duration, followingSpeech + delay < duration else { return nil }
        return target
    }
}
