// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ViewerCore

/// Exports the template a translation is written against, and checks a finished study translation
/// with the code the app imports it with. It only reads its inputs and never replaces a file.
let usage = """
    Usage: seiun-srt.sh export SOURCE OUTPUT_PREFIX      writes OUTPUT_PREFIX.srt and OUTPUT_PREFIX.json
           seiun-srt.sh validate SOURCE TRANSLATED_SRT   needs every line, each with one word table
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// One `Word | Reading | Romaji | Meaning` table whose rows all have four filled cells.
func wordRows(in translation: String) -> Int? {
    let rows = translation.split(separator: "\n").filter { $0.hasPrefix("|") }.map { line in
        line.dropFirst().split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }
    guard rows.count > 2, rows[0] == ["Word", "Reading", "Romaji", "Meaning", ""],
          rows[1].count == 5, rows[1].dropLast().allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0 == "-" || $0 == ":" } }),
          rows.dropFirst(2).allSatisfy({ $0.count == 5 && $0[4].isEmpty && $0.prefix(4).allSatisfy { !$0.isEmpty } })
    else { return nil }
    return rows.count - 2
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 3 else { fail(usage) }
do {
    let sourceURL = URL(fileURLWithPath: arguments[1])
    let sourceData = try Data(contentsOf: sourceURL)
    let track = try SubtitleTrack(data: sourceData, filename: sourceURL.lastPathComponent)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    switch arguments[0] {
    case "export":
        struct Corpus: Encodable { let sourceSHA256, sourceFingerprint: String, cues: [SubtitleCue] }
        let prefix = arguments[2]
        try Data(PretranslatedSRT.render(source: track).utf8)
            .write(to: URL(fileURLWithPath: prefix + ".srt"), options: .withoutOverwriting)
        try encoder.encode(Corpus(sourceSHA256: ContentHash.data(sourceData), sourceFingerprint: track.fingerprint, cues: track.cues))
            .write(to: URL(fileURLWithPath: prefix + ".json"), options: .withoutOverwriting)
        print("Exported \(track.cues.count) lines")
    case "validate":
        struct Report: Encodable {
            let sourceLines, importedLines, wordRows: Int
            let sourceFingerprint, sourceSHA256, translationSHA256: String
        }
        let translation = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
        let lines = try PretranslatedSRT.parse(translation, source: track)
        guard lines.map(\.cue.id) == track.cues.map(\.id) else {
            fail("Only \(lines.count) of \(track.cues.count) lines are translated")
        }
        var rows = 0
        for (index, line) in lines.enumerated() {
            guard let count = wordRows(in: line.translation) else { fail("Line \(index + 1) needs one word table with four filled cells per row") }
            rows += count
        }
        print(String(decoding: try encoder.encode(Report(
            sourceLines: track.cues.count, importedLines: lines.count, wordRows: rows, sourceFingerprint: track.fingerprint,
            sourceSHA256: ContentHash.data(sourceData), translationSHA256: ContentHash.data(translation))), as: UTF8.self))
    default: fail(usage)
    }
} catch {
    fail(error.localizedDescription)
}
