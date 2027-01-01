// SPDX-License-Identifier: GPL-3.0-or-later
#if SEIUN_MAC_BUILD
import Foundation

@MainActor enum StudyVocabulary {
    nonisolated struct Row: Equatable, Sendable {
        let surface: String
        let reading: String?
        let meaning: String?
        /// In the displayed subtitle, not the Markdown or raw cue with hidden ruby.
        let range: NSRange?
    }

    /// Hover changes the lesson body often. Retain only this lesson's alignment.
    final class Cache {
        private var last: (markdown: String, text: String, rows: [Int: Row])?
        func rows(markdown: String, text: String) -> [Int: Row] {
            if let last, last.markdown == markdown, last.text.utf8.elementsEqual(text.utf8) { return last.rows }
            let rows = StudyVocabulary.rows(markdown: markdown, text: text)
            last = (markdown, text, rows)
            return rows
        }
    }

    /// Textual numbers each table's header as row zero and does not expose a table
    /// ID to cell styles. Leave ambiguous multi-table notes alone. Use the renderer's
    /// presentation intents so formatting inside a cell never splits a word.
    static func rows(markdown: String, text: String) -> [Int: Row] {
        guard let parsed = try? VideoStudyNotesParser().attributedString(for: markdown) else { return [:] }
        var tableID: Int?
        var rowID: Int?
        var cells = [[String]]()
        for (intent, range) in parsed.runs[\.presentationIntent] {
            guard let parts = intent?.components, let table = parts.first(where: {
                if case .table = $0.kind { return true }
                return false
            }), case .table(let columns) = table.kind else { continue }
            guard parts.count == 3, case .tableCell(let column) = parts[0].kind,
                  (2...4).contains(columns.count), columns.indices.contains(column),
                  tableID == nil || tableID == table.identity else { return [:] }
            tableID = table.identity
            if rowID != parts[1].identity {
                cells.append(Array(repeating: "", count: columns.count))
                rowID = parts[1].identity
            }
            cells[cells.count - 1][column] = String(parsed[range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let header = cells.first?.map({ $0.lowercased() }),
              ["word", "japanese", "term", "expression"].contains(header[0]) else { return [:] }
        let reading = header.firstIndex { ["reading", "reading (furigana)", "furigana", "kana"].contains($0) }
        let meaning = header.firstIndex { ["meaning", "definition", "translation", "gloss"].contains($0) }
        guard reading != nil || meaning != nil else { return [:] }

        var rows = [Int: Row]()
        var cursor = text.startIndex
        for index in cells.indices.dropFirst() {
            let cells = cells[index]
            let surface = cells[0]
            guard !surface.isEmpty else { continue }
            // A repeated particle or homograph belongs to the next occurrence.
            // Keep unmatched dictionary forms for a verified inflection lookup on click.
            let span = text.range(of: surface, range: cursor..<text.endIndex)
            if let span { cursor = span.upperBound }
            func value(_ column: Int?) -> String? {
                guard let column, !cells[column].isEmpty else { return nil }
                return cells[column]
            }
            rows[index] = Row(surface: surface, reading: value(reading), meaning: value(meaning),
                              range: span.map { NSRange($0, in: text) })
        }
        return rows
    }
}
#endif
