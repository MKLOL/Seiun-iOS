// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Only Apple's newly generated video captions pass through here. A repair
/// sees the original audio with some context, never a neighboring subtitle.
nonisolated enum VideoSpeechRefinement {
    struct Gap {
        let before: PodcastTranscriptLine
        let after: PodcastTranscriptLine
        let window: Range<Double>

        var length: Double { after.start - before.end }
    }

    static func gaps(in speech: SpeechTranscription, audible: Set<Int>) -> [Gap] {
        guard var previous = speech.lines.first, !audible.isEmpty,
              speech.duration.isFinite, speech.duration > 0 else { return [] }
        var candidates: [Gap] = []
        for line in speech.lines.dropFirst() {
            // Overlapping results can end out of order.
            defer { if line.end > previous.end { previous = line } }
            let start = previous.end, end = line.start
            guard start >= 0, end <= speech.duration, end < 36_000_000,
                  (6...30).contains(end - start) else { continue }
            // Ignore the seconds touching either known utterance. Silence
            // or a single transient is not a reason to run the model again.
            let interior = Int(start) + 1 ..< Int(end)
            guard interior.lazy.filter({ audible.contains($0) }).prefix(2).count == 2 else { continue }
            let window = max(0, start - 6) ..< min(speech.duration, end + 6)
            candidates.append(Gap(before: previous, after: line, window: window))
        }
        // One pass only. Limit both model startups and additional audio.
        var budget = min(180, speech.duration * 0.20)
        var selected: [Gap] = []
        for gap in candidates.sorted(by: { $0.length > $1.length }) {
            let seconds = gap.window.upperBound - gap.window.lowerBound
            guard seconds <= budget else { continue }
            budget -= seconds
            selected.append(gap)
            if selected.count == 6 { break }
        }
        return selected
    }

    /// Context can change the transcription at either edge. Accept only
    /// complete, previously uncovered utterances, without replacing originals.
    static func recovered(_ lines: [PodcastTranscriptLine], in gap: Gap) -> [PodcastTranscriptLine] {
        func key(_ text: String) -> String {
            text.precomposedStringWithCompatibilityMapping.filter { $0.isLetter || $0.isNumber }
        }
        let left = key(gap.before.text), right = key(gap.after.text)
        var lastEnd = gap.before.end
        var recovered: [PodcastTranscriptLine] = []
        for var line in lines {
            line.start += gap.window.lowerBound
            line.end += gap.window.lowerBound
            guard line.start >= lastEnd, line.end <= gap.after.start, line.end - line.start >= 0.10 else { continue }
            let text = key(line.text)
            guard text.count >= 2, !left.hasSuffix(text), !right.hasPrefix(text),
                  !(left.count >= 3 && text.hasPrefix(left)),
                  !(right.count >= 3 && text.hasSuffix(right)),
                  !recovered.contains(where: { key($0.text) == text }) else { continue }
            recovered.append(line)
            lastEnd = line.end
        }
        return recovered
    }

    static func refine(_ speech: SpeechTranscription, audible: Set<Int>,
                       progress: @Sendable (SpeechTranscriptionStage) -> Void,
                       retry: @Sendable (Range<Double>) async throws -> [PodcastTranscriptLine]) async throws -> SpeechTranscription {
        try Task.checkCancellation()
        let windows = gaps(in: speech, audible: audible)
        var lines = speech.lines
        for (index, gap) in windows.enumerated() {
            try Task.checkCancellation()
            do {
                let result = try await retry(gap.window)
                lines += recovered(result, in: gap)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A quiet passage or an unavailable second pass must not
                // discard the successful first transcription.
            }
            try Task.checkCancellation()
            progress(.transcribing(0.90 + 0.10 * Double(index + 1) / Double(windows.count)))
        }
        if windows.isEmpty { progress(.transcribing(1)) }
        if lines.count != speech.lines.count { lines.sort { $0.start < $1.start } }
        return SpeechTranscription(lines: timed(lines, duration: speech.duration), duration: speech.duration)
    }

    /// The on-device timestamps commonly include a short lead-in. Keep a
    /// portion of short replies audible after their caption appears. Work
    /// backwards so a shorter adjustment cannot create an overlap at a cut.
    static func timed(_ lines: [PodcastTranscriptLine], duration: Double) -> [PodcastTranscriptLine] {
        var result = lines
        var next = duration
        for i in lines.indices.reversed() {
            let line = lines[i]
            let shift = max(0, min(0.3, (line.end - line.start) / 3, next - line.end))
            result[i].start += shift
            result[i].end += shift
            next = result[i].start
        }
        return result
    }
}
