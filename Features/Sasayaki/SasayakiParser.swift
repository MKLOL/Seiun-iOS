//
//  SasayakiParser.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import ViewerCore

nonisolated struct SasayakiParser {
    /// Reuse the video reader's size, line and timestamp validation before matching.
    static func parseCues(from data: Data) throws -> [SasayakiCue] {
        let track = try SubtitleTrack(data: data, filename: "audiobook.srt")
        return track.cues.enumerated().map { index, cue in
            SasayakiCue(id: String(index), startTime: cue.start, endTime: cue.end, text: cue.text)
        }
    }
}
