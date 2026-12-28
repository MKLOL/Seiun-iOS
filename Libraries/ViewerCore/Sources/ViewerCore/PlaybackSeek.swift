import Foundation

/// A decoder's clock may still describe the old frame after a seek is requested.
/// Keep the requested position on screen until the clock confirms the new frame.
public struct PlaybackSeek: Sendable {
    public enum Result: Equatable, Sendable {
        case waiting
        case landed(Double)
        case timedOut
    }

    public let target: Double
    public let startedAt: TimeInterval
    private let sourceClock: Double?
    private var maximumPlaybackRate = 0.0
    public init(target: Double, startedAt: TimeInterval, sourceClock: Double? = nil, playbackRate: Double = 0) {
        self.target = target
        self.startedAt = startedAt
        self.sourceClock = sourceClock
        includePlaybackRate(playbackRate)
    }

    /// Keep an upper bound when the user plays or changes speed before acknowledgement.
    public mutating func includePlaybackRate(_ rate: Double) {
        if rate.isFinite { maximumPlaybackRate = max(maximumPlaybackRate, rate) }
    }

    public func sample(_ clock: Double, at now: TimeInterval) -> Result {
        // VLC seeks can land just before a cue's exact timestamp.
        if clock.isFinite, clock >= 0, abs(clock - target) <= 1 {
            // During a paused step the previous subtitle can be inside the
            // tolerance. Keep the chosen cue until playback actually resumes.
            if maximumPlaybackRate == 0, let sourceClock, sourceClock.isFinite, sourceClock >= 0 {
                return .landed(target)
            }
            return .landed(clock)
        }
        // The first observed clock may already have played past the one-second landing window.
        // Accept that progress only if it also proves displacement from the old clock: elapsed
        // time alone must never turn a cached pre-seek position into an acknowledgement.
        // A source already inside the immediate tolerance has satisfied that contract already.
        let elapsed = max(0, now - startedAt)
        let advance = elapsed * maximumPlaybackRate
        if clock.isFinite, clock >= 0, elapsed.isFinite, advance.isFinite,
           let sourceClock, sourceClock.isFinite, sourceClock >= 0,
           clock >= target - 1, clock <= target + advance + 1,
           (abs(sourceClock - target) <= 1 ||
            target > sourceClock && clock > sourceClock + advance + 1 ||
            target < sourceClock && clock < sourceClock - 1) {
            return .landed(clock)
        }
        return now - startedAt >= 15 ? .timedOut : .waiting
    }

    /// A millisecond seek can be just below the intended integer in binary.
    /// Truncation can reopen the preceding subtitle instead of the chosen one.
    public static func milliseconds(_ time: Double) -> Int32 {
        guard time.isFinite, time > 0 else { return 0 }
        return Int32(min(Double(Int32.max - 1), (time * 1_000).rounded()))
    }

    public static func clamp(_ time: Double, duration: Double) -> Double {
        guard time.isFinite, duration.isFinite, duration > 0 else { return 0 }
        let maximum = min(max(0, duration - 0.1), Double(Int32.max) / 1000)
        return min(max(0, time), maximum)
    }

    /// Decoder interpolation can briefly report a position far beyond the media length.
    /// Reject that sample; clamping it would falsely jump to the end and save bad progress.
    public static func validatedClock(_ clock: Double, duration: Double) -> Double? {
        guard clock.isFinite, clock >= 0,
              !(duration.isFinite && duration > 0 && clock > duration) else { return nil }
        return clock
    }
}
