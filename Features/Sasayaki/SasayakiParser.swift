//
//  SasayakiParser.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation

nonisolated struct SasayakiParser {
    static func parseCues(from data: Data) -> [SasayakiCue] {
        /*
         1
         00:00:19,124 --> 00:00:22,016
         ＊シックスイヤーザー号、
         
         2
         00:00:24,148 --> 00:00:28,468
         渚　それはある日の、あたし達にとっては日常の光景だった。
         */
        String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n\n")
            .enumerated()
            .compactMap { index, block in
                let lines = block
                    .components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                guard let timingLineIndex = lines.firstIndex(where: { $0.contains("-->") }),
                      timingLineIndex + 1 < lines.count else {
                    return nil
                }
                
                let times = lines[timingLineIndex].components(separatedBy: "-->")
                // A malformed/non-standard subtitle (bad or missing timestamps) must be skipped,
                // not crash the import. parseTimestamp returns nil on anything unparseable.
                guard times.count >= 2,
                      let startTime = parseTimestamp(times[0]),
                      let endTime = parseTimestamp(times[1]), endTime > startTime else {
                    return nil
                }
                let text = lines[(timingLineIndex + 1)...].joined(separator: "\n")
                return SasayakiCue(
                    id: String(index),
                    startTime: startTime,
                    endTime: endTime,
                    text: text
                )
            }
    }
    
    private static func parseTimestamp(_ timestamp: String) -> Double? {
        let parts = timestamp
            .replacingOccurrences(of: ",", with: ".")
            .trimmingCharacters(in: .whitespaces)
            .components(separatedBy: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]),
              hours.isFinite, hours >= 0, minutes.isFinite, (0..<60).contains(minutes),
              seconds.isFinite, (0..<60).contains(seconds) else {
            return nil
        }
        return hours * 3600 + minutes * 60 + seconds
    }
}
