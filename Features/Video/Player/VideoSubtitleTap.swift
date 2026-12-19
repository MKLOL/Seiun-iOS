//
//  VideoSubtitleTap.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import ViewerCore

/// The word under a tap on a subtitle: what to look up, what precedes it on its line, and how far
/// a dictionary match reaches in the cue's own text. Offsets are UTF-16, as WebKit reports them.
struct VideoSubtitleTap {
    let query: String
    let precedingText: String
    let offset: Int
    private let suffix: String

    init?(text: String, offset: Int, scanLength: Int) {
        let source = text as NSString
        guard offset >= 0, offset < source.length,
              source.rangeOfComposedCharacterSequence(at: offset).location == offset else { return nil }
        self.offset = offset
        suffix = source.substring(from: offset)
        query = JapaneseTap.scan(Furigana.stripInlineReadings(suffix), limit: scanLength)
        guard !query.isEmpty else { return nil }
        // A cue may span speakers. A line break or an opening speaker dash
        // must not make a word at the start of the line look like a particle.
        let line = source.substring(to: offset).components(separatedBy: .newlines).last ?? ""
        let prefix = Furigana.stripInlineReadings(line)
        precedingText = prefix.allSatisfy { $0.isWhitespace || "-－–—―".contains($0) }
            ? "" : JapaneseTap.context(prefix)
    }

    /// Where the matched word ends in the cue. The query has inline readings folded away, so the
    /// match is mapped back onto the text as written; without a match one character is marked.
    func endOffset(matched: String?) -> Int {
        guard let matched else {
            return offset + (suffix as NSString).rangeOfComposedCharacterSequence(at: 0).length
        }
        return offset + Furigana.originalExtent(matchedUTF16: matched.utf16.count, in: suffix)
    }
}
