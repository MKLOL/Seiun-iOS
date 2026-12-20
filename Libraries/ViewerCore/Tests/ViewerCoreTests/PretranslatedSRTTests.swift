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
