// From Hoshi Video. SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import ViewerCore

final class PretranslatedSRTTests: XCTestCase {
    private func source() throws -> SubtitleTrack {
        try SubtitleTrack(data: Data("1\n00:00:01,100 --> 00:00:04,200\n日本語\n\n2\n00:00:01,100 --> 00:00:04,200\n同時\n\n3\n00:00:08,000 --> 00:00:09,001\n最後\n".utf8), filename: "ja.srt")
    }
    func testImportDisambiguatesIdenticalTimingsWithCueNumber() throws {
        let track = try source()
        let lines = try PretranslatedSRT.parse(Data("2\n00:00:01,100 --> 00:00:04,200\nAt the same time.\nNote: simultaneous dialogue.\n".utf8), source: track)
        XCTAssertEqual(lines.count, 1); XCTAssertEqual(lines[0].cue.text, "同時")
        XCTAssertTrue(lines[0].translation.contains("Note:"))
    }
    func testOverlappingSourceOrderAndPlaybackTemplateBothMatchWholeTracks() throws {
        let japanese = "1\n00:00:01,000 --> 00:00:08,000\n看板\n\n2\n00:00:01,000 --> 00:00:03,000\n挨拶"
        let track = try SubtitleTrack(data: Data(japanese.utf8), filename: "episode.ja.srt")
        XCTAssertEqual(track.cues.map(\.text), ["挨拶", "看板"])
        let first = "1\n00:00:01,000 --> 00:00:08,000\nSign"
        let second = "2\n00:00:01,000 --> 00:00:03,000\nGreeting"
        let imported = try PretranslatedSRT.parse(Data((first + "\n\n" + second).utf8), source: track)
        let lines = Dictionary(uniqueKeysWithValues: imported.map { ($0.cue.id, $0.translation) })
        XCTAssertEqual(lines, [track.cues[0].id: "Greeting", track.cues[1].id: "Sign"])
        let partial = try PretranslatedSRT.parse(Data(second.utf8), source: track)
        XCTAssertEqual(partial.first?.cue, track.cues.first)
        let exported = PretranslatedSRT.render(source: track, translations: lines)
        let reread = try PretranslatedSRT.parse(Data(exported.utf8), source: track)
        XCTAssertEqual(reread.map(\.translation), ["Greeting", "Sign"])
        // Picking an order per block would accept both numbers for the same cue.
        let mixed = first + "\n\n2\n00:00:01,000 --> 00:00:08,000\nAlso sign"
        XCTAssertThrowsError(try PretranslatedSRT.parse(Data(mixed.utf8), source: track))
    }
    func testSourceNumbersMatchWhenTheFileHasEmptyCuesOrStartsAtZero() throws {
        func cue(_ number: Int, _ second: Int, _ text: String) -> String {
            "\(number)\n00:00:0\(second),000 --> 00:00:0\(second + 1),000\n\(text)\n"
        }
        func track(_ cues: [String]) throws -> SubtitleTrack {
            try SubtitleTrack(data: Data(cues.joined(separator: "\n").utf8), filename: "ja.srt")
        }
        func read(_ translated: [String], _ track: SubtitleTrack) throws -> [String: String] {
            Dictionary(uniqueKeysWithValues: try PretranslatedSRT.parse(Data(translated.joined(separator: "\n").utf8), source: track)
                .map { ($0.cue.text, $0.translation) })
        }
        let blank = try track([cue(1, 1, "一"), cue(2, 3, ""), cue(3, 5, "三"), "4\n00:00:07,000 --> 00:00:07,000\n長さなし\n", cue(5, 8, "五")])
        XCTAssertEqual(try read([cue(1, 1, "One"), cue(3, 5, "Three"), cue(5, 8, "Five")], blank), ["一": "One", "三": "Three", "五": "Five"])
        XCTAssertEqual(try read([cue(5, 8, "Five")], blank), ["五": "Five"], "A partial file keeps the same numbers")
        let faithful = [cue(1, 1, "One"), cue(2, 3, ""), cue(3, 5, "Three"), "4\n00:00:07,000 --> 00:00:07,000\nNo length\n", cue(5, 8, "Five")]
        XCTAssertEqual(try read(faithful, blank), ["一": "One", "三": "Three", "五": "Five"], "The cues never shown may be translated or left blank too")
        XCTAssertThrowsError(try read([cue(1, 1, "One"), cue(2, 3, "Not blank"), cue(3, 5, "Three")], blank))
        XCTAssertThrowsError(try read([cue(1, 1, ""), cue(3, 5, "Three")], blank), "A line that is shown needs its translation")
        XCTAssertThrowsError(try read([cue(2, 3, "")], blank), "Nothing to import")
        let zero = try track([cue(0, 1, "零"), cue(1, 3, "一"), cue(2, 5, "二")])
        XCTAssertEqual(try read([cue(0, 1, "Zero"), cue(1, 3, "One"), cue(2, 5, "Two")], zero), ["零": "Zero", "一": "One", "二": "Two"])
        for source in [blank, zero] {
            let words = Dictionary(uniqueKeysWithValues: source.cues.map { ($0.id, "Line \($0.text)") })
            let exported = PretranslatedSRT.render(source: source, translations: words)
            XCTAssertTrue(exported.hasPrefix("1\n"), "Hoshi still numbers its own files from 1")
            let reread = try PretranslatedSRT.parse(Data(exported.utf8), source: source)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: reread.map { ($0.cue.id, $0.translation) }), words)
        }
        XCTAssertThrowsError(try read([cue(0, 1, "Zero"), cue(1, 4, "Wrong time")], zero))
        // Numbers that repeat or run backwards cannot identify a line.
        let restarted = try track([cue(1, 1, "一"), cue(2, 3, "二"), cue(1, 5, "三")])
        XCTAssertThrowsError(try read([cue(1, 5, "Three")], restarted))
        XCTAssertEqual(try read([cue(3, 5, "Three")], restarted), ["三": "Three"])
    }
    func testPartialTranslationThatFitsTwoSimultaneousLinesIsRefusedInsteadOfGuessed() throws {
        let long = "1\n00:00:00,000 --> 00:00:05,000\n", second = "2\n00:00:00,000 --> 00:00:03,000\n"
        let third = "3\n00:00:00,000 --> 00:00:03,000\n"
        let track = try SubtitleTrack(data: Data((long + "甲\n\n" + second + "乙\n\n" + third + "丙").utf8), filename: "ja.srt")
        XCTAssertEqual(track.cues.map(\.text), ["乙", "丙", "甲"])
        // Line 2 is 乙 in the file and 丙 in playback order. Both share these timestamps.
        XCTAssertThrowsError(try PretranslatedSRT.parse(Data((second + "Second").utf8), source: track)) {
            XCTAssertTrue($0 is PretranslatedSRT.InvalidFile)
            XCTAssertTrue($0.localizedDescription.contains("Cue 2"), $0.localizedDescription)
        }
        // A number or timestamp that fits one order settles it for the whole file.
        for text in [second + "Second\n\n" + third + "Third", long + "First\n\n" + second + "Second"] {
            let lines = try PretranslatedSRT.parse(Data(text.utf8), source: track)
            XCTAssertEqual(lines.first { $0.translation == "Second" }?.cue.text, "乙")
        }
        // Book Sync writes playback numbers, so its partial copies are never ambiguous.
        let exported = PretranslatedSRT.render(source: track, translations: [track.cues[1].id: "Third"])
        XCTAssertTrue(exported.hasPrefix("2\n"))
        XCTAssertEqual(try PretranslatedSRT.parse(Data(exported.utf8), source: track, exported: true).map(\.cue.text), ["丙"])
        XCTAssertEqual(try PretranslatedSRT.parse(Data((third + "Third").utf8), source: track, exported: true).map(\.cue.text), ["丙"])
    }
    func testTemplateAndPartialExportRoundTrip() throws {
        let track = try source()
        XCTAssertEqual(try PretranslatedSRT.parse(Data(PretranslatedSRT.render(source: track).utf8), source: track).count, 3)
        let rendered = PretranslatedSRT.render(source: track, translations: [track.cues[2].id: "The end."])
        XCTAssertTrue(rendered.hasPrefix("3\n"))
        XCTAssertEqual(try PretranslatedSRT.parse(Data(rendered.utf8), source: track).first?.translation, "The end.")
    }
    func testJapaneseSidecarRetainsReadingsAndLiteralMarkup() throws {
        let body = "WEBVTT\n\n00:00:00.123 --> 00:00:04.500\n🌙 &lt;笑&gt; <ruby>星<rt>ほし</rt></ruby>&amp;<ruby>雲<rt>くも</rt></ruby>。\n"
        let source = try SubtitleTrack(data: Data(body.utf8), filename: "jp.vtt")
        let transmitted = PretranslatedSRT.japaneseSRT(source: source)
        let received = try SubtitleTrack(data: Data(transmitted.utf8), filename: "jp.srt")
        XCTAssertEqual(source.cues, received.cues)
        XCTAssertEqual(received.cues.first?.readings?.count, 2)
        XCTAssertEqual(received.cues.first?.text, "🌙 <笑> 星&雲。")
    }
    func testJapaneseSidecarKeepsWholeLinesAroundABlankOne() throws {
        let ass = "[Events]\nFormat: Start, End, Text\nDialogue: 0:00:01.00,0:00:02.00,上\\N\\N\\h\\N下\nDialogue: 0:00:03.00,0:00:04.00,次"
        let vtt = "WEBVTT\n\n00:01.000 --> 00:02.000\n<ruby>星<rt>ほし</rt></ruby>\n<c></c>\nと<ruby>雲<rt>くも</rt></ruby>\n"
        for (text, name, expected) in [(ass, "ja.ass", ["上\n下", "次"]), (vtt, "ja.vtt", ["星\nと雲"])] {
            let source = try SubtitleTrack(data: Data(text.utf8), filename: name)
            XCTAssertTrue(source.cues[0].text.contains("\n\n"), "The player still shows the gap")
            let received = try SubtitleTrack(data: Data(PretranslatedSRT.japaneseSRT(source: source).utf8), filename: "ja.srt")
            XCTAssertEqual(received.cues.map(\.text), expected)
            XCTAssertEqual(received.cues.map(\.start), source.cues.map(\.start))
            XCTAssertEqual(received.cues.map(\.readings), source.cues.map(\.withoutBlankLines.readings))
        }
        let moved = try SubtitleTrack(data: Data(vtt.utf8), filename: "ja.vtt").cues[0].withoutBlankLines
        XCTAssertEqual(moved.readings, [SubtitleReading(offset: 0, surface: "星", reading: "ほし"), SubtitleReading(offset: 3, surface: "雲", reading: "くも")])
    }
    func testWrongTimingsRejectWholeFile() throws {
        let text = "1\n00:00:01,100 --> 00:00:04,200\nValid\n\n3\n00:00:08,100 --> 00:00:09,001\nWrong\n"
        XCTAssertThrowsError(try PretranslatedSRT.parse(Data(text.utf8), source: source()))
    }
    func testMalformedDuplicateAndUnknownNumbersRejected() throws {
        let valid = "1\n00:00:01,100 --> 00:00:04,200\nEnglish\n"
        for text in ["", "```srt\n" + valid + "```", valid + "\n" + valid, "999\n00:00:01,100 --> 00:00:04,200\nUnknown", "1\n00:00:01,100 --> 00:00:04,200\n"] {
            XCTAssertThrowsError(try PretranslatedSRT.parse(Data(text.utf8), source: source()))
        }
    }
    func testBlankTranslationOfALineThatIsNeverShownIsAccepted() throws {
        let one = "1\n00:00:01,000 --> 00:00:02,000\n", three = "3\n00:00:05,000 --> 00:00:06,000\n"
        for (name, second) in [("tags only", "2\n00:00:03,000 --> 00:00:04,000\n{\\an8}\n\n"),
                               ("no length", "2\n00:00:03,000 --> 00:00:03,000\n音\n\n"),
                               ("blank", "2\n00:00:03,000 --> 00:00:04,000\n\n\n")] {
            let track = try SubtitleTrack(data: Data((one + "一\n\n" + second + three + "三").utf8), filename: "ja.srt")
            XCTAssertEqual(track.cues.count, 2, name)
            let timing = second.components(separatedBy: "\n")[1]
            let file = one + "One\n\n2\n" + timing + "\n\n\n" + three + "Three"
            XCTAssertEqual(try PretranslatedSRT.parse(Data(file.utf8), source: track).map(\.translation), ["One", "Three"], name)
            let missing = one + "\n\n" + three + "Three"
            XCTAssertThrowsError(try PretranslatedSRT.parse(Data(missing.utf8), source: track), "\(name): a shown line needs its text")
        }
    }
    func testWindowsLinesAndBOMAccepted() throws {
        let text = "\u{FEFF}1\r\n00:00:01,100 --> 00:00:04,200\r\nJapanese language.\r\n"
        XCTAssertEqual(try PretranslatedSRT.parse(Data(text.utf8), source: source()).first?.translation, "Japanese language.")
    }
    func testExtraSeparatorsAndParagraphExport() throws {
        let track = try source()
        let rendered = PretranslatedSRT.render(source: track, translations: [track.cues[0].id: "Hello.\n\nA note.", track.cues[2].id: "Goodbye."])
        let parsed = try PretranslatedSRT.parse(Data(rendered.replacingOccurrences(of: "\n\n", with: "\n\n\n\n").utf8), source: track)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].translation, "Hello.\nA note.")
    }
    func testNonFiniteAndUnboundedSourceTimesRejected() {
        for value in ["inf:00:00,000", "1e99:00:00,000", "10000:00:00,000", "nan:00:00,000"] {
            XCTAssertNil(SubtitleTrack.seconds(value))
            XCTAssertThrowsError(try SubtitleTrack(data: Data("1\n00:00:00,000 --> \(value)\nText\n".utf8), filename: "bad.srt"))
        }
    }
    func testImportedCacheKeyIndependentOfAPISettingsButBoundToSource() throws {
        let track = try source(), cue = track.cues[0]
        let entry = TranslationEntry(movieID: "movie", subtitleHash: track.fingerprint, cue: cue, translation: "English", model: PretranslatedSRT.model, prompt: PretranslatedSRT.prompt)
        XCTAssertEqual(entry.id, PretranslatedSRT.key(movieID: "movie", track: track, cue: cue))
        XCTAssertNotEqual(entry.id, PretranslatedSRT.key(movieID: "other", track: track, cue: cue))
    }
}
