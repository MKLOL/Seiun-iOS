// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// A word table is useful only at a known first glyph in the exact OCR bubble.
nonisolated struct MangaWordContext: Sendable {
    let id: String
    let text: String
    let offset: Int

    init?(message: [String: Any]) {
        guard let source = message["mangaContext"] as? [String: Any],
              let block = source["id"] as? String, !block.isEmpty,
              let text = source["text"] as? String,
              let offset = source["offset"] as? Int, (0..<text.utf16.count).contains(offset) else { return nil }
        self.id = block
        self.text = text
        self.offset = offset
    }

    @concurrent
    func word(folder: String?, scan: String) async -> String? {
        guard let folder, !Task.isCancelled,
              let lesson = PretranslationStore.shared.lookup(blockId: id, bubbleText: text, folder: folder),
              lesson.bubbleText == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return alignedWord(explanation: lesson.explanation, scan: scan)
    }

    // Cache only extracted surfaces, keyed by the exact explanation. The OCR text and
    // the tapped position are always matched afresh. Synced edits get a different key.
    private final class SurfaceCache: @unchecked Sendable {
        let values = NSCache<NSString, NSArray>()
        init() { values.countLimit = 128 }
    }
    private static let cache = SurfaceCache()

    private static func surfaces(_ explanation: String) -> [String] {
        let key = explanation as NSString
        if let words = cache.values.object(forKey: key) as? [String] { return words }
        guard let parsed = try? AttributedString(markdown: explanation) else { return [] }
        // Foundation parses the Markdown table. Read its first column, ignoring
        // formatting runs inside a cell and refusing a second, unrelated table.
        var cells = [String]()
        var list = [String]()
        for (intent, range) in parsed.runs[\.presentationIntent] {
            guard let components = intent?.components, let cell = components.first else { continue }
            if case .tableCell(columnIndex: 0) = cell.kind {
                cells.append(String(parsed[range].characters).trimmingCharacters(in: .whitespacesAndNewlines))
            } else if components.contains(where: { if case .listItem = $0.kind { return true }; return false }) {
                // Older lessons give each word as one Markdown list item with a
                // kana/romaji annotation. Foundation has already parsed the list.
                let item = parsed[range].characters
                guard item.contains(":") else { continue }
                list.append(String(item.prefix { !"【（(:".contains($0) }))
            }
        }
        let terms = cells.first?.lowercased() == "word" ? Array(cells.dropFirst()) : list
        let trim = CharacterSet.punctuationCharacters.union(.symbols)
        let words = terms.map { $0.filter { !$0.isWhitespace }.trimmingCharacters(in: trim) }.filter { !$0.isEmpty }
        if explanation.utf8.count <= 16_384 { cache.values.setObject(words as NSArray, forKey: key) }
        return words
    }

    func alignedWord(explanation: String, scan: String) -> String? {
        let words = Self.surfaces(explanation)
        guard !words.isEmpty else { return nil }
        let tapped = String(decoding: text.utf16.prefix(offset), as: UTF16.self).filter { !$0.isWhitespace }.count
        let source = text.filter { !$0.isWhitespace }
        var remaining = source[...]
        var found: String?
        for word in words {
            remaining = remaining.drop(while: { $0.isPunctuation || $0.isSymbol })
            guard remaining.hasPrefix(word) else { return nil }
            if source.distance(from: source.startIndex, to: remaining.startIndex) == tapped, scan.hasPrefix(word) {
                found = word
            }
            remaining = remaining.dropFirst(word.count)
        }
        guard remaining.allSatisfy({ $0.isPunctuation || $0.isSymbol }) else { return nil }
        return found
    }
}
