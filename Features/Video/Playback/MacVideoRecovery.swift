// SPDX-License-Identifier: GPL-3.0-or-later

#if SEIUN_MAC_BUILD
import Foundation

/// VLCKit queues Play and Pause but applies a time change immediately. On Mac a
/// paused seek can leave the output repeating its paused picture even after
/// audio and both cumulative video counters advance. A seek while actually
/// playing restores presentation. Never infer a freeze from a low frame rate.
nonisolated struct MacPausedSeek {
    private var pending = false
    private var resumedAt: TimeInterval?
    private var firstAudio = 0

    mutating func didSeek(paused: Bool) {
        pending = paused
        resumedAt = nil
    }

    mutating func interrupt() {
        resumedAt = nil
    }

    /// Coalesce key repeats and momentary Play/Pause taps. Resolve the target
    /// from the live clock when this fires, never from the old seek target.
    mutating func needsRefresh(audio: Int, at now: TimeInterval) -> Bool {
        guard pending else { return false }
        guard let resumedAt else {
            self.resumedAt = now
            firstAudio = audio
            return false
        }
        guard now - resumedAt >= 0.9, audio > firstAudio else { return false }
        pending = false
        return true
    }
}

/// Both VLC counters matter. A renderer can repeat an old picture while the decoder
/// is stuck, or the decoder can run ahead while the renderer stops accepting frames.
nonisolated struct VideoPictureProgress {
    private struct Counter {
        var count = 0
        var lastChange: TimeInterval = 0
        var regularUpdates = 0
        var audioUpdates = 0

        mutating func stalled(_ value: Int, audioAdvanced: Bool, at now: TimeInterval) -> Bool {
            if value != count {
                // A cover image or slideshow never establishes regular video output.
                let regular = count > 0 && value > count && now - lastChange <= 0.6
                regularUpdates = regular ? regularUpdates + 1 : 0
                count = value
                lastChange = now
                audioUpdates = 0
            } else if audioAdvanced, regularUpdates >= 4 {
                audioUpdates += 1
                if audioUpdates >= 5, now - lastChange >= 2.5 { return true }
            }
            return false
        }
    }

    private var decoder = Counter()
    private var renderer = Counter()
    private var previousAudio = 0
    private var lastAudio: TimeInterval = 0

    mutating func stalled(decoded: Int, displayed: Int, audio: Int, at now: TimeInterval) -> Bool {
        if audio <= 0 || audio < previousAudio || now - lastAudio >= 1 {
            self = Self()
        }
        let advanced = audio > previousAudio
        if advanced { previousAudio = audio; lastAudio = now }
        let decodeStall = decoder.stalled(decoded, audioAdvanced: advanced, at: now)
        let renderStall = renderer.stalled(displayed, audioAdvanced: advanced, at: now)
        guard decodeStall || renderStall else { return false }
        // No repeated seeks. Only healthy video output can arm another retry.
        self = Self()
        return true
    }
}
#endif
