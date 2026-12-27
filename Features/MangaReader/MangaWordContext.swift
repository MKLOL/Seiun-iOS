// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import NaturalLanguage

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

    /// Suggest a word only inside verified OCR text. The caller still requires
    /// a dictionary match for the whole token before moving the highlight.
    @concurrent
    func containingWord(scan: String, limit: Int) async -> (word: String, prefix: String)? {
        guard offset > 0, limit > 1, !Task.isCancelled,
              let tap = String.Index(String.Index(utf16Offset: offset, in: text), within: text) else { return nil }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.japanese)
        tokenizer.string = text
        let range = tokenizer.tokenRange(at: tap)
        guard range.contains(tap), range.lowerBound < tap,
              scan.utf8.starts(with: text[tap..<range.upperBound].utf8) else { return nil }
        let word = String(text[range])
        guard word.unicodeScalars.count <= limit,
              word.range(of: #"^[\p{Han}ぁ-ゖァ-ヺー々ｦ-ﾟ]+$"#, options: .regularExpression) != nil else { return nil }
        return (word, String(text[range.lowerBound..<tap]))
    }

    typealias Word = JapaneseTap.StudyWord

    @concurrent
    func word(folder: String?, scan: String) async -> Word? {
        guard let folder, !Task.isCancelled,
              let explanation = PretranslationStore.shared.studyExplanation(
                blockId: id, bubbleText: text, folder: folder
              ) else { return nil }
        return alignedWord(explanation: explanation, scan: scan)
    }

    // Store parsed rows, never offsets. Each tap still has to match the complete
    // OCR bubble and the exact first glyph. Edited explanations use a new key.
    private final class RowCache: @unchecked Sendable {
        let values = NSCache<NSString, NSArray>()
        init() { values.countLimit = 128 }
    }
    private static let cache = RowCache()

    private static func words(_ explanation: String) -> [Word] {
        let key = explanation as NSString
        if let words = cache.values.object(forKey: key) as? [Word] { return words }
        guard let parsed = try? AttributedString(markdown: explanation) else { return [] }
        let words = rows(in: parsed)
        if explanation.utf8.count <= 16_384 { cache.values.setObject(words as NSArray, forKey: key) }
        return words
    }

    private static func kana(_ label: String) -> String? {
        label.range(of: #"^[ぁ-ゖゝゞァ-ヺヽヾー]+$"#, options: .regularExpression) != nil ? label : nil
    }

    private static func rows(in parsed: AttributedString) -> [Word] {
        // Foundation identifies table boundaries and combines formatting within
        // a cell. A second table or an unfamiliar schema makes a lesson ambiguous.
        var tableID: Int?
        var rowID: Int?
        var cells = [[String]]()
        for (intent, range) in parsed.runs[\.presentationIntent] {
            guard let parts = intent?.components, let table = parts.last, case .table(let columns) = table.kind else { continue }
            guard parts.count == 3, columns.count == 4, case .tableCell(let index) = parts[0].kind,
                  (0..<4).contains(index), tableID == nil || tableID == table.identity,
                  parsed[range].runs.allSatisfy({
                      $0.link == nil && $0.inlinePresentationIntent?.contains(.inlineHTML) != true
                  }) else { return [] }
            tableID = table.identity
            if parts[1].identity != rowID {
                rowID = parts[1].identity
                cells.append(["", "", "", ""])
            }
            cells[cells.count - 1][index] = String(parsed[range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if tableID == nil { return legacyRows(in: parsed) }
        guard cells.first == ["Word", "Furigana", "Romaji", "Meaning"] else { return [] }
        var result = [Word]()
        for row in cells.dropFirst() {
            guard !row[0].isEmpty, !row[1].isEmpty, !row[3].isEmpty else { return [] }
            result.append(Word(surface: row[0], reading: kana(row[1]), meaning: row[3]))
        }
        return result
    }

    // Older lessons have one "Words: …" line or a labelled bullet list.
    private static func legacyRows(in parsed: AttributedString) -> [Word] {
        var runs = parsed.runs[\.presentationIntent].makeIterator()
        guard let (intent, range) = runs.next(), let parts = intent?.components,
              parts.count == 1, case .paragraph = parts[0].kind else { return [] }
        // Foundation renders a Markdown soft break as a space, but preserves its
        // intent. Only the first physical line belongs to an inline Words lesson.
        var heading = ""
        for run in parsed[range].runs {
            if run.inlinePresentationIntent?.intersection([.softBreak, .lineBreak]).isEmpty == false { break }
            guard run.link == nil, run.inlinePresentationIntent?.contains(.inlineHTML) != true else { return [] }
            heading += String(parsed[run.range].characters)
        }
        var lines = [String]()
        if heading.hasPrefix("Words: ") {
            // Keep semicolons inside 【kana; romaji】 intact.
            lines = String(heading.dropFirst(7)).replacingOccurrences(
                of: #";\s+(?![^;【】]*】)"#, with: "\n", options: .regularExpression
            ).components(separatedBy: "\n")
        } else {
            guard heading == "Words" || heading == "Word by word" else { return [] }
            var listID: Int?
            while let (intent, range) = runs.next(), let parts = intent?.components,
                  parts.count == 3, case .paragraph = parts[0].kind, case .listItem = parts[1].kind,
                  case .unorderedList = parts[2].kind, listID == nil || listID == parts[2].identity {
                guard parsed[range].runs.allSatisfy({
                    $0.link == nil && $0.inlinePresentationIntent?.contains(.inlineHTML) != true
                }) else { return [] }
                listID = parts[2].identity
                lines.append(String(parsed[range].characters))
            }
        }

        var words = [Word]()
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return [] }
            let meaning = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            let term = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let surface = term.prefix { !"【（(".contains($0) }.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !surface.isEmpty, !meaning.isEmpty else { return [] }
            var reading: String?
            if let opening = term.firstIndex(where: { "【（(".contains($0) }) {
                let closing: Character = term[opening] == "【" ? "】" : (term[opening] == "（" ? "）" : ")")
                guard term.last == closing else { return [] }
                let label = term[term.index(after: opening)...].dropLast().prefix { !";,、".contains($0) }
                reading = kana(label.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            words.append(Word(surface: surface, reading: reading, meaning: meaning))
        }
        return words
    }

    func alignedWord(explanation: String, scan: String) -> Word? {
        let words = Self.words(explanation)
        guard !words.isEmpty else { return nil }
        // A voiced kana can span two UTF-16 units. Compare whole kana, but
        // advance using the actual bubble so every later offset stays exact.
        var remaining = text[...]
        var found: Word?
        let gaps = CharacterSet.punctuationCharacters.union(.symbols).union(.whitespacesAndNewlines)
        for word in words {
            while let next = remaining.first, next != word.surface.first, next.unicodeScalars.allSatisfy(gaps.contains) {
                remaining.removeFirst()
            }
            let tapped = remaining.startIndex.utf16Offset(in: text) == offset
            var raw = ""
            for _ in word.surface {
                while let next = remaining.first, next == "\n" || next == "\r" || next == "\r\n" {
                    remaining.removeFirst()
                }
                guard let glyph = remaining.popFirst() else { return nil }
                raw.append(glyph)
            }
            let normalized = JapaneseTap.dictionaryQuery(word.surface)
            guard JapaneseTap.dictionaryQuery(raw) == normalized else { return nil }
            if tapped, JapaneseTap.dictionaryQuery(scan).hasPrefix(normalized) { found = word }
        }
        return remaining.unicodeScalars.allSatisfy(gaps.contains) ? found : nil
    }
}
