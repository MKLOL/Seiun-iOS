// SPDX-License-Identifier: GPL-3.0-or-later

#if SEIUN_MAC_BUILD
import Foundation
import OSLog

/// Uses the statistics the player already reads. A seek, even a paused one,
/// is not a reason to restart audio. Watch for audio outrunning a stuck picture.
nonisolated struct MacVideoRecovery {
    private struct Sample {
        let decoded, displayed, lost, audio: Int
        let time: TimeInterval
    }

    private var picture: Sample?
    private var lastAudio: Sample?
    private var audioUpdates = 0
    private var regularUpdates = 0
    private var armed = false

    /// Keep evidence that this movie has regular video, but never count time
    /// paused, seeking, buffering or changing speed toward a stall.
    mutating func interrupt() {
        picture = nil
        lastAudio = nil
        audioUpdates = 0
        regularUpdates = 0
    }

    /// Log just the counter changes for an automatic recovery. No file names,
    /// media contents or periodic background logging.
    func logStall() {
        guard let start = picture, let end = lastAudio else { return }
        Logger(subsystem: "com.ristache.seiun", category: "Playback").notice(
            "Video stalled. Decoded \(end.decoded - start.decoded), displayed \(end.displayed - start.displayed), lost \(end.lost - start.lost), audio \(end.audio - start.audio)"
        )
    }

    /// A failed seekability check leaves the next audio sample eligible.
    /// Only fresh, regular video can arm another automatic attempt.
    mutating func needsRefresh(decoded: Int, displayed: Int, lost: Int, audio: Int,
                               at now: TimeInterval) -> Bool {
        let sample = Sample(decoded: decoded, displayed: displayed, lost: lost, audio: audio, time: now)
        guard let previous = lastAudio, let baseline = picture,
              now - previous.time < 1, audio >= previous.audio, decoded >= previous.decoded,
              displayed >= previous.displayed, lost >= previous.lost else {
            interrupt()
            if audio > 0 {
                lastAudio = sample
                picture = sample
            }
            return false
        }
        guard audio > previous.audio else { return false }
        lastAudio = sample

        // VLC can redisplay the previous picture. Require both a new decoded
        // frame that wasn't dropped and a display update, even if batched apart.
        let elapsed = now - baseline.time
        if decoded - baseline.decoded > lost - baseline.lost, displayed > baseline.displayed {
            regularUpdates = elapsed <= 0.6 ? regularUpdates + 1 : 0
            if regularUpdates >= 4 { armed = true }
            audioUpdates = 0
            picture = sample
            return false
        }

        audioUpdates += 1
        return armed && audioUpdates >= 5 && elapsed >= 2
    }
}
#endif
