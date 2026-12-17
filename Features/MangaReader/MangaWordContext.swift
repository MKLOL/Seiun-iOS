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

    func alignedWord(explanation: String, scan: String) -> String? {
        guard let parsed = try? AttributedString(markdown: explanation) else { return nil }
        // Foundation parses the Markdown table. Read its first column, ignoring
        // formatting runs inside a cell and refusing a second, unrelated table.
        var cells = [String]()
        for (intent, range) in parsed.runs[\.presentationIntent] {
            guard let cell = intent?.components.first, case .tableCell(columnIndex: 0) = cell.kind else { continue }
            let value = String(parsed[range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            cells.append(value)
        }
        guard cells.first?.lowercased() == "word" else { return nil }
        let tapped = String(decoding: text.utf16.prefix(offset), as: UTF16.self).filter { !$0.isWhitespace }.count
        let source = text.filter { !$0.isWhitespace }
        var remaining = source[...]
        var found: String?
        for cell in cells.dropFirst() {
            let word = cell.filter { !$0.isWhitespace }.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
            if word.isEmpty { continue }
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
