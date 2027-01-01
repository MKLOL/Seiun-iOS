import XCTest
@testable import ViewerCore

final class SubtitleTests: XCTestCase {
    func testStartedCueCountChangesUnderALingeringSignAndReverses() throws {
        let t = try track("""
        1
        00:00:00,500 --> 00:00:20,000
        看板

        2
        00:00:03,400 --> 00:00:04,000
        会話

        3
        00:00:03,400 --> 00:00:05,000
        返事
        """)
        XCTAssertEqual(t.active(at: 1), t.active(at: 6))
        XCTAssertEqual(t.startedCueCount(at: 1), 1)
        XCTAssertEqual(t.startedCueCount(at: 6), 3)
        XCTAssertEqual(t.startedCueCount(at: 3.6, delay: 0.2), 3)
        XCTAssertEqual(t.startedCueCount(at: 3.599, delay: 0.2), 1)
        XCTAssertEqual(t.startedCueCount(at: 1, delay: 0.6), 0)
        XCTAssertEqual(t.startedCueCount(at: 21), 3)
        XCTAssertEqual(t.startedCueCount(at: .nan), 0)
        XCTAssertEqual(t.startedCueCount(at: 1, delay: .infinity), 0)
    }

    func testStartedCueCountMatchesChronologicalPrefixAcrossOverlaps() throws {
        let lines = (0..<60).map { n in
            String(format: "%d\n00:00:%02d,100 --> 00:00:%02d,900\n行%d", n + 1, n / 2, n / 2 + 4, n)
        }
        let t = try track(lines.joined(separator: "\n\n"))
        XCTAssertEqual(t.cues.count, 60)
        for step in -20...320 {
            let videoTime = Double(step) / 10
            for offset in [-0.25, 0.0, 0.4] {
                let time = SubtitleTrack.subtitleTime(at: videoTime, delay: offset)
                let started = t.cues.prefix { $0.start <= time }
                XCTAssertEqual(t.startedCueCount(at: videoTime, delay: offset), started.count)
                XCTAssertEqual(t.active(at: videoTime, delay: offset), started.filter { $0.end > time })
            }
        }
    }

    func testDisplayLimitBoundsOverlappingCuesAndTiedEndingsWithoutTruncatingHistory() throws {
        let simultaneous = (1...500).map { "\($0)\n00:00:01,000 --> 00:00:10,000\n字幕\($0)" }
        let t = try track((simultaneous + [
            "501\n00:00:02,000 --> 00:00:03,000\n短い",
            "502\n00:00:12,000 --> 00:00:16,000\n一",
            "503\n00:00:13,000 --> 00:00:17,000\n二"
        ]).joined(separator: "\n\n"))
        XCTAssertEqual(t.cues.count, 503)
        let expected = Array(t.cues[492..<500])
        XCTAssertEqual(t.active(at: 4, limit: 8), expected, "An expired cue must not take a slot")
        XCTAssertEqual(t.active(at: 11, keepLast: true, limit: 8), expected)
        XCTAssertTrue(t.active(at: 11, limit: 8).isEmpty)
        XCTAssertTrue(t.active(at: 4, limit: 0).isEmpty)
        XCTAssertEqual(t.active(at: 14, limit: 8), Array(t.cues.suffix(2)))
        XCTAssertEqual(t.active(at: 4).count, 500)
        XCTAssertEqual(t.active(at: 11, keepLast: true).count, 500)
    }

    func testPreviousPlaybackCueStepsByLineAndReplaysMostRecentInGaps() throws {
        let t = try track("1\n00:00:01,000 --> 00:00:03,000\n一\n\n2\n00:00:08,000 --> 00:00:10,000\n二\n\n3\n00:00:15,000 --> 00:00:20,000\n三")
        XCTAssertNil(t.previousPlaybackCue(at: 0.9))
        XCTAssertNil(t.previousPlaybackCue(at: 1))
        XCTAssertNil(t.previousPlaybackCue(at: 2))
        XCTAssertEqual(t.previousPlaybackCue(at: 8), t.cues[0])
        XCTAssertEqual(t.previousPlaybackCue(at: 9.9), t.cues[0], "B goes to the preceding line, even midway through the current line")
        XCTAssertEqual(t.previousPlaybackCue(at: 10), t.cues[1])
        XCTAssertEqual(t.previousPlaybackCue(at: 14), t.cues[1], "A blank or lingering-subtitle gap replays the latest line")
        XCTAssertEqual(t.previousPlaybackCue(at: 100), t.cues[2], "Replay the last line from EOF")
        var position = 17.0
        for expected in [8.0, 1.0] {
            position = try XCTUnwrap(t.previousPlaybackCue(at: position)).start
            XCTAssertEqual(position, expected, "Repeated presses step back using the requested seek position")
        }
        XCTAssertNil(t.previousPlaybackCue(at: position))
    }
    func testPreviousPlaybackCueDelayAndFloatingPointBoundary() throws {
        let t = try track("1\n00:00:01,000 --> 00:00:03,000\n一\n\n2\n00:00:08,250 --> 00:00:10,000\n二\n\n3\n00:00:15,000 --> 00:00:20,000\n三")
        for delay in [-2.5, 0, 0.3, 600] {
            XCTAssertEqual(t.previousPlaybackCue(at: 16 + delay, delay: delay), t.cues[1])
            let target = t.cues[1].start + delay
            XCTAssertEqual(t.previousPlaybackCue(at: target, delay: delay), t.cues[0])
        }
        XCTAssertEqual(t.previousPlaybackCue(at: 8.25.nextDown), t.cues[0], "Roundoff at a requested cue start must not repeat or skip a boundary")
        XCTAssertEqual(t.previousPlaybackCue(at: 8.249), t.cues[0], "An actual pre-cue gap replays the most recent line")
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertNil(t.previousPlaybackCue(at: value))
            XCTAssertNil(t.previousPlaybackCue(at: 10, delay: value))
        }
    }
    func testPreviousPlaybackCueTreatsSimultaneousStartsAsOneBoundary() throws {
        let t = try track("1\n00:00:01,000 --> 00:00:10,000\n長い\n\n2\n00:00:02,000 --> 00:00:03,000\n短い\n\n3\n00:00:04,000 --> 00:00:05,000\n同時一\n\n4\n00:00:04,000 --> 00:00:08,000\n同時二")
        XCTAssertEqual(t.previousPlaybackCue(at: 4.5), t.cues[1])
        XCTAssertEqual(t.previousPlaybackCue(at: 6), t.cues[1], "The longer same-start line keeps that boundary active")
        XCTAssertEqual(t.previousPlaybackCue(at: 3.5), t.cues[1], "The ended later line can replay while an older long line still overlaps")
        XCTAssertEqual(t.previousPlaybackCue(at: 2), t.cues[0])
        XCTAssertEqual(t.previousPlaybackCue(at: 9), t.cues[3])
    }
    func testPreviousPlaybackCueRepeatsAtQuantizedSeekWithOverlap() throws {
        let t = try track("1\n00:00:01,000 --> 00:00:04,000\n一\n\n2\n00:00:01,901 --> 00:00:03,000\n二\n\n3\n00:00:05,000 --> 00:00:06,000\n三")
        let delay = 0.1
        let previous = try XCTUnwrap(t.previousPlaybackCue(at: 5.5, delay: delay))
        XCTAssertEqual(previous, t.cues[1])
        let target = previous.start + delay
        XCTAssertEqual(t.previousPlaybackCue(at: target, delay: delay), t.cues[0], "Delay roundoff must not skip the still-active older cue")
        let decoderTime = Double(Int32(target * 1000)) / 1000
        XCTAssertEqual(t.previousPlaybackCue(at: decoderTime, delay: delay), t.cues[0])
        XCTAssertEqual(t.previousPlaybackCue(at: target - 0.001, delay: delay), t.cues[0], "Allow VLC's one millisecond seek truncation")
        XCTAssertNil(t.previousPlaybackCue(at: target - 0.0011, delay: delay), "Do not treat a genuinely upcoming cue as started")
    }
    func testKeepLastSubtitleFillsGapsAndRespectsSeeksAndDelay() throws {
        let t = try track("1\n00:00:02,000 --> 00:00:03,000\n一\n\n2\n00:00:13,000 --> 00:00:14,000\n二")
        XCTAssertTrue(t.active(at: 1.99, keepLast: true).isEmpty)
        for time in [3.0, 8.0, 12.999] {
            XCTAssertEqual(t.active(at: time, keepLast: true), [t.cues[0]])
            XCTAssertTrue(t.active(at: time).isEmpty, "Listening statistics must still use original cue times")
        }
        XCTAssertEqual(t.active(at: 13, keepLast: true), [t.cues[1]])
        XCTAssertEqual(t.active(at: 100, keepLast: true), [t.cues[1]])
        // A rewind recomputes from the clock; it cannot retain a later line from before the seek.
        XCTAssertEqual(t.active(at: 4, keepLast: true), [t.cues[0]])
        XCTAssertTrue(t.active(at: 0, keepLast: true).isEmpty)
        XCTAssertEqual(t.active(at: 14.9, delay: 2, keepLast: true), [t.cues[0]])
        XCTAssertEqual(t.active(at: 15, delay: 2, keepLast: true), [t.cues[1]])
        XCTAssertEqual(t.active(at: 11, delay: -2, keepLast: true), [t.cues[1]])
        XCTAssertTrue(t.active(at: .nan, keepLast: true).isEmpty)
    }
    func testASSPreservesLiteralAngleBracketsAndTimeLabelClampsExtremes() throws {
        let ass = """
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,{\\i1}<テレビの声>\\Nこんにちは
        """
        let parsed = try track(ass, extension: "ass")
        XCTAssertEqual(parsed.cues.count, 1)
        XCTAssertEqual(parsed.cues[0].text, "<テレビの声>\nこんにちは")
        XCTAssertEqual(TimeLabel.format(.nan), "0:00")
        XCTAssertEqual(TimeLabel.format(.infinity), "0:00")
        XCTAssertEqual(TimeLabel.format(-5), "0:00")
        XCTAssertFalse(TimeLabel.format(1e25).isEmpty)
    }
    func testKeepLastPreservesOverlapsAndKeepsOnlyLastVisibleGroup() throws {
        let t = try track("1\n00:00:01,000 --> 00:00:10,000\n長い\n\n2\n00:00:02,000 --> 00:00:03,000\n短い\n\n3\n00:00:04,000 --> 00:00:10,000\n同時\n\n4\n00:00:20,000 --> 00:00:21,000\n次")
        XCTAssertEqual(t.active(at: 2.5, keepLast: true), Array(t.cues.prefix(2)))
        XCTAssertEqual(t.active(at: 3, keepLast: true), [t.cues[0]])
        XCTAssertEqual(t.active(at: 15, keepLast: true), [t.cues[0], t.cues[2]])
        XCTAssertEqual(t.active(at: 20, keepLast: true), [t.cues[3]])
    }
    func track(_ text: String, extension ext: String = "srt") throws -> SubtitleTrack {
        try SubtitleTrack(data: Data(text.utf8), filename: "test." + ext)
    }
    func testSRTBOMCRLFMultilineAndFormatting() throws {
        let t = try track("\u{FEFF}1\r\n00:00:01,500 --> 00:00:03,000\r\n<i>日本語</i>\r\n二行目 &amp; 三行目\r\n\r\n2\r\n00:00:04,000 --> 00:00:05,000\r\n次")
        XCTAssertEqual(t.cues.count, 2)
        XCTAssertEqual(t.cues[0].text, "日本語\n二行目 & 三行目")
        XCTAssertEqual(t.active(at: 1.499).count, 0)
        XCTAssertEqual(t.active(at: 1.5).count, 1)
        XCTAssertEqual(t.active(at: 3).count, 0)
    }
    func testDelayBothDirectionsAndBoundaries() throws {
        let t = try track("1\n00:00:02,000 --> 00:00:03,000\n言葉")
        XCTAssertTrue(t.active(at: 2.9, delay: 1).isEmpty)
        XCTAssertEqual(t.active(at: 3, delay: 1).first?.text, "言葉")
        XCTAssertTrue(t.active(at: 4, delay: 1).isEmpty)
        XCTAssertEqual(t.active(at: 1, delay: -1).first?.text, "言葉")
    }
    func testDelayedAdjacentCuesAtExactAndQuantizedSeekBoundaries() throws {
        func stamp(_ ms: Int) -> String {
            String(format: "00:%02d:%02d,%03d", ms / 60_000, ms / 1_000 % 60, ms % 1_000)
        }
        let text = (1...500).map { "\($0)\n\(stamp($0 * 317)) --> \(stamp(($0 + 1) * 317))\n駅\($0)" }
        let t = try track(text.joined(separator: "\n\n"))
        XCTAssertEqual(t.cues.count, 500)
        var checked = 0
        for i in 1..<t.cues.count {
            let cue = t.cues[i]
            for step in -120...120 {
                let delay = Double(step) * 0.05
                let boundary = cue.start + delay
                if boundary < 0 { continue }
                let target = Double(PlaybackSeek.milliseconds(boundary)) / 1_000
                guard t.active(at: boundary, delay: delay).first == cue,
                      t.active(at: target, delay: delay, keepLast: true).first == cue,
                      t.active(at: target - 0.001, delay: delay).first == t.cues[i - 1],
                      !t.active(at: cue.end + delay, delay: delay).contains(cue),
                      t.previousPlaybackCue(at: target, delay: delay) == t.cues[i - 1] else {
                    return XCTFail("Wrong subtitle at \(boundary) s with delay \(delay) and seek target \(target)")
                }
                checked += 1
            }
        }
        XCTAssertEqual(checked, 119_290)
    }

    func testOverlappingAndUnsortedCuesAgainstLinearSearch() throws {
        let text = "1\n00:00:05,000 --> 00:00:06,000\n短い\n\n2\n00:00:01,000 --> 00:00:20,000\n長い\n\n3\n00:00:02,000 --> 00:00:03,000\n一瞬\n\n4\n00:00:05,000 --> 00:00:09,000\n重なる"
        let t = try track(text)
        for tick in 0...250 {
            let time = Double(tick) / 10
            XCTAssertEqual(Set(t.active(at: time).map(\.id)), Set(t.cues.filter { $0.start <= time && time < $0.end }.map(\.id)))
        }
    }
    func testWebVTTWithIdentifiersAndSettings() throws {
        let t = try track("WEBVTT\n\nintro\n00:01.200 --> 00:03.400 align:start position:10%\n<c.jp>こんにちは</c>\n\n", extension: "vtt")
        XCTAssertEqual(t.cues.first?.text, "こんにちは")
        XCTAssertEqual(t.cues.first?.start, 1.2)
    }
    func testWebVTTRubyPreservesReadingWithoutDuplicatingVisibleText() throws {
        let t = try track("WEBVTT\n\n00:01.000 --> 00:03.000\n<ruby>日本語<rp>(</rp><rt>にほんご</rt><rp>)</rp></ruby>です", extension: "vtt")
        XCTAssertEqual(t.cues[0].text, "日本語です")
        let html = Furigana.html(Furigana.tokens(t.cues[0].text, readings: t.cues[0].readings ?? []), showReadings: true)
        XCTAssertTrue(html.contains("<rt>にほんご</rt>"))
        XCTAssertFalse(html.contains("日本語にほんご"))
    }
    func testMixedKanaKanjiRubyKeepsAuthoritativeBoundaryAndOffsets() throws {
        let t = try track("WEBVTT\n\n00:01.000 --> 00:03.000\n  彼は<ruby>食べ物<rt>たべもの</rt></ruby>と<ruby>東<rt>とう</rt>京<rt>きょう</rt></ruby>  ", extension: "vtt")
        XCTAssertEqual(t.cues[0].text, "彼は食べ物と東京")
        let tokens = Furigana.tokens(t.cues[0].text, readings: t.cues[0].readings ?? [])
        XCTAssertTrue(tokens.contains(RubyToken(surface: "食べ物", reading: "たべもの", offset: 2)))
        XCTAssertTrue(tokens.contains(RubyToken(surface: "東", reading: "とう", offset: 6)))
        XCTAssertTrue(tokens.contains(RubyToken(surface: "京", reading: "きょう", offset: 7)))
        XCTAssertEqual(tokens.map(\.surface).joined(), "彼は食べ物と東京")
        XCTAssertFalse(tokens.contains { $0.surface == "物" && $0.reading == "たべもの" })
    }
    func testASSCommasOverridesNewlinesAndDrawing() throws {
        let t = try track("[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\nDialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,{\\i1}日本語, yes\\N次の行\nDialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,{\\p1}m 0 0 l 1 1", extension: "ass")
        XCTAssertEqual(t.cues.count, 1)
        XCTAssertEqual(t.cues[0].text, "日本語, yes\n次の行")
    }
    func testUTF16AndShiftJIS() throws {
        let input = "1\n00:00:01,000 --> 00:00:02,000\n日本語"
        let utf16 = Data([0xff, 0xfe]) + input.data(using: .utf16LittleEndian)!
        XCTAssertEqual(try SubtitleTrack(data: utf16, filename: "a.srt").cues[0].text, "日本語")
        XCTAssertEqual(try SubtitleTrack(data: input.data(using: .shiftJIS)!, filename: "a.srt").cues[0].text, "日本語")
    }
    func testMalformedAndZeroLengthCues() throws {
        XCTAssertThrowsError(try track("not subtitles"))
        XCTAssertThrowsError(try track("1\n00:00:04,000 --> 00:00:03,000\n逆"))
        XCTAssertThrowsError(try track("1\n00:99:00 --> 01:40:00\n一"))
        XCTAssertThrowsError(try track("1\nnan:00:00 --> 01:00:00\n一"))
        XCTAssertEqual(try track("1\n01:02:03.45 --> 01:02:04\n一").cues[0].start, 3723.45)
    }
    func testPositioningTagsAndDirectionMarksAreNotShown() throws {
        let t = try track(#"""
        1
        00:00:01,000 --> 00:00:02,000
        {\an8}上の字幕

        2
        00:00:03,000 --> 00:00:04,000
        &lrm;（男）はい&rlm;
        {\an8\pos(10,20)}<i>斜体</i>です{\r}

        3
        00:00:05,000 --> 00:00:06,000
        {\an8}彼は<ruby>食べ物<rt>たべもの</rt></ruby>と

        4
        00:00:07,000 --> 00:00:08,000
        {笑} &amp;lrm; {\an8
        """#)
        XCTAssertEqual(t.cues.map(\.text), ["上の字幕", "（男）はい\n斜体です", "彼は食べ物と", #"{笑} &lrm; {\an8"#])
        XCTAssertEqual(t.cues[2].readings, [SubtitleReading(offset: 2, surface: "食べ物", reading: "たべもの")])
        // Translations saved while the tags were still shown must stay with their lines.
        XCTAssertEqual(t.cues[0].id, SubtitleCue(start: 1, end: 2, text: #"{\an8}上の字幕"#, ordinal: 0).id)
        XCTAssertEqual(t.cues[1].id, SubtitleCue(start: 3, end: 4, text: "&lrm;（男）はい&rlm;\n{\\an8\\pos(10,20)}斜体です{\\r}", ordinal: 1).id)
        XCTAssertThrowsError(try track("1\n00:00:01,000 --> 00:00:02,000\n{\\an8}"), "Nothing but tags is nothing to read")
    }
    func testLineOfOnlyTagsIsHiddenButKeepsItsNumberInTranslatedFiles() throws {
        let t = try track("1\n00:00:01,000 --> 00:00:02,000\n一\n\n2\n00:00:03,000 --> 00:00:04,000\n{\\an8}\n\n3\n00:00:05,000 --> 00:00:06,000\n三")
        XCTAssertEqual(t.cues.map(\.text), ["一", "三"])
        XCTAssertTrue(t.active(at: 3.5).isEmpty)
        // Versions that show the tags count this line, and refuse a file numbered any other way.
        let third = "3\n00:00:05,000 --> 00:00:06,000\nThree\n"
        XCTAssertEqual(PretranslatedSRT.render(source: t, translations: [t.cues[1].id: "Three"]), third)
        XCTAssertEqual(PretranslatedSRT.render(source: t), "1\n00:00:01,000 --> 00:00:02,000\n一\n\n3\n00:00:05,000 --> 00:00:06,000\n三\n")
        // They could also hold a translation for it.
        for exported in [true, false] {
            let lines = try PretranslatedSRT.parse(Data(("2\n00:00:03,000 --> 00:00:04,000\n{\\an8}\n\n" + third).utf8), source: t, exported: exported)
            XCTAssertEqual(lines.map(\.translation), ["Three"])
            XCTAssertEqual(lines.first?.cue, t.cues[1])
        }
    }
    func testMissingBlankLineDoesNotLoseNextCue() throws {
        let t = try track("1\n00:00:01,000 --> 00:00:02,000\n一\n2\n00:00:03,000 --> 00:00:04,000\n二")
        XCTAssertEqual(t.cues.map(\.text), ["一", "二"])
    }
    func testDistinctRepeatedDialogueAndStableIDs() throws {
        let source = "1\n00:00:01,000 --> 00:00:02,000\nはい\n\n2\n00:00:03,000 --> 00:00:04,000\nはい"
        let t = try track(source)
        XCTAssertNotEqual(t.cues[0].id, t.cues[1].id)
        XCTAssertEqual(t.cues, try track(source).cues)
    }
}

final class FuriganaAlignmentTests: XCTestCase {
    func testAutomaticFirstPersonUsesTheConversationalReading() {
        let text = "🦉 私 が話す。私たちの私物と私立の学校"
        let tokens = Furigana.tokens(text)
        XCTAssertEqual(tokens.map(\.surface).joined(), text)
        let pronouns = tokens.filter { $0.surface == "私" }
        XCTAssertEqual(pronouns.map(\.reading), ["わたし", "わたし"])
        XCTAssertEqual(pronouns.first?.offset, 3)
        XCTAssertEqual(tokens.first { $0.surface == "私物" }?.reading, "しぶつ")
        XCTAssertEqual(tokens.first { $0.surface == "私立" }?.reading, "しりつ")
        XCTAssertTrue(Furigana.html(tokens, showReadings: true).contains("<ruby>私<rt>わたし</rt></ruby>"))
    }

    func testFirstPersonKeepsFormalAndSuppliedReadings() {
        for text in ["私ども", "私共"] {
            XCTAssertEqual(Furigana.tokens(text).first?.reading, "わたくし")
        }
        let tokens = Furigana.tokens("私と私", readings: [.init(offset: 0, surface: "私", reading: "わたくし")])
        XCTAssertEqual(tokens.first, RubyToken(surface: "私", reading: "わたくし", offset: 0))
        XCTAssertEqual(tokens.last, RubyToken(surface: "私", reading: "わたし", offset: 2, isAutomaticReading: true))
        XCTAssertEqual(Furigana.tokens("私(あたし)の").first, RubyToken(surface: "私", reading: "あたし", offset: 0))
    }

    func testAuthoredReadingsCannotSplitAComposedCharacter() {
        let text = "か\u{3099}く"
        let partial = SubtitleReading(offset: 0, surface: "か", reading: "か")
        let whole = SubtitleReading(offset: 0, surface: "か\u{3099}", reading: "が")
        XCTAssertEqual(Furigana.validReadings([partial, whole], in: text), [whole])
    }

    func testAuthoredNarrationUsesTheRecordedReadingsAndPreservesOffsets() {
        let text = "🐧日本語と私"
        let tokens = Furigana.tokens(text, readings: [
            .init(offset: .max, surface: "日本語", reading: "だめ"),
            .init(offset: .min, surface: "日本語", reading: "だめ"),
            .init(offset: 2, surface: "日本語", reading: "にほんご"),
            .init(offset: 6, surface: "私", reading: "わたし")
        ])
        XCTAssertEqual(tokens.map(\.surface).joined(), text)
        XCTAssertEqual(tokens.first { $0.surface == "日本語" }?.reading, "にほんご")
        XCTAssertEqual(tokens.first { $0.surface == "私" }?.reading, "わたし")
        XCTAssertEqual(Furigana.tokens("日本", readings: [.init(offset: 0, surface: "日本", reading: "にっぽん")]).first?.reading, "にっぽん")
    }

    func testAutomaticReadingUsesKanaAnchorsWithoutSplittingWords() {
        let token = RubyToken(surface: "運び込ま", reading: "はこびこま", offset: 7, isAutomaticReading: true)
        XCTAssertEqual(Furigana.displaySegments(for: token), [
            RubyToken(surface: "運", reading: "はこ", offset: 7),
            RubyToken(surface: "び", reading: nil, offset: 8),
            RubyToken(surface: "込", reading: "こ", offset: 9),
            RubyToken(surface: "ま", reading: nil, offset: 10)
        ])
        XCTAssertEqual(Furigana.html([token], showReadings: true), "<span data-offset=\"7\"><ruby>運<rt>はこ</rt></ruby>び<ruby>込<rt>こ</rt></ruby>ま</span>")
        XCTAssertEqual(Furigana.html([token], showReadings: false), "<span data-offset=\"7\">運び込ま</span>")
    }
    func testKanaPrefixesSuffixesAndUTF16Offsets() {
        for (surface, reading, expected) in [
            ("お父さん", "おとうさん", [RubyToken(surface: "お", reading: nil, offset: 2), RubyToken(surface: "父", reading: "とう", offset: 3), RubyToken(surface: "さん", reading: nil, offset: 4)]),
            ("食べ物", "たべもの", [RubyToken(surface: "食", reading: "た", offset: 2), RubyToken(surface: "べ", reading: nil, offset: 3), RubyToken(surface: "物", reading: "もの", offset: 4)]),
            ("𠮷ノ家", "よしのや", [RubyToken(surface: "𠮷", reading: "よし", offset: 2), RubyToken(surface: "ノ", reading: nil, offset: 4), RubyToken(surface: "家", reading: "や", offset: 5)])
        ] {
            XCTAssertEqual(Furigana.displaySegments(for: RubyToken(surface: surface, reading: reading, offset: 2, isAutomaticReading: true)), expected)
        }
    }
    func testSuppliedAmbiguousAndUnalignableReadingsKeepTheirBoundary() {
        let supplied = RubyToken(surface: "食べ物", reading: "たべもの", offset: 4)
        XCTAssertEqual(Furigana.displaySegments(for: supplied), [supplied])
        for (surface, reading) in [("甲の乙", "あのいのう"), ("食べ物", "しょくもつ"), ("漢・字", "かんじ")] {
            let token = RubyToken(surface: surface, reading: reading, offset: 0, isAutomaticReading: true)
            XCTAssertEqual(Furigana.displaySegments(for: token), [token])
        }
    }
    func testAutomaticReadingProvenanceSurvivesExplicitNeighbors() {
        let tokens = Furigana.tokens("名食べ物", readings: [.init(offset: 0, surface: "名", reading: "な")])
        let html = Furigana.html(tokens, showReadings: true)
        XCTAssertTrue(html.contains("<ruby>食<rt>た</rt></ruby>べ<ruby>物<rt>もの</rt></ruby>"), html)
        XCTAssertEqual(tokens.map(\.surface).joined(), "名食べ物")
    }
}

final class InlineReadingTests: XCTestCase {
    func testStrippedQueryAndOriginalHighlightExtentAgree() {
        // A ruby-folded reading and a bare parenthetical both vanish from the lookup query.
        let suffix = "漢字(かんじ)を読(よ)む（ね）"
        XCTAssertEqual(Furigana.stripInlineReadings(suffix), "漢字を読む")
        // 漢字 alone: the reading starts exactly where the match ends and is not included.
        XCTAssertEqual(Furigana.originalExtent(matchedUTF16: 2, in: suffix), 2)
        // 漢字を: the folded reading in the middle is added back.
        XCTAssertEqual(Furigana.originalExtent(matchedUTF16: 3, in: suffix), ("漢字(かんじ)を" as NSString).length)
        // 漢字を読む spans two readings.
        XCTAssertEqual(Furigana.originalExtent(matchedUTF16: 5, in: suffix), ("漢字(かんじ)を読(よ)む" as NSString).length)
        // Never past the end of the original text.
        XCTAssertEqual(Furigana.originalExtent(matchedUTF16: 99, in: suffix), (suffix as NSString).length)
        XCTAssertEqual(Furigana.originalExtent(matchedUTF16: 0, in: suffix), 0)
    }
    func testBareParentheticalDoesNotSkewTheExtent() {
        let suffix = "そう（ね）だよ"
        XCTAssertEqual(Furigana.stripInlineReadings(suffix), "そうだよ")
        XCTAssertEqual(Furigana.originalExtent(matchedUTF16: 2, in: suffix), 2)
        XCTAssertEqual(Furigana.originalExtent(matchedUTF16: 4, in: suffix), (suffix as NSString).length)
    }
    func testExtensionKanjiReceiveReadingsAndOffsets() {
        let tokens = Furigana.tokens("𠮷野家(よしのや)へ")
        XCTAssertEqual(tokens.first?.surface, "𠮷野家")
        XCTAssertEqual(tokens.first?.reading, "よしのや")
        XCTAssertEqual(tokens.last?.offset, ("𠮷野家(よしのや)" as NSString).length)
    }
}

final class SpacedReadingTests: XCTestCase {
    func testSpacedNameReadingFoldsIntoOneRubyAndLeavesTheQuery() {
        let text = "（円谷光彦(つぶらや みつひこ)）"
        let tokens = Furigana.tokens(text)
        let name = tokens.first { $0.surface == "円谷光彦" }
        XCTAssertEqual(name?.reading, "つぶらやみつひこ")
        XCTAssertEqual(name?.offset, 1)
        XCTAssertFalse(Furigana.html(tokens, showReadings: true).contains("(つぶらや"))
        XCTAssertEqual(Furigana.stripInlineReadings(text), "（円谷光彦）")
        XCTAssertEqual(Furigana.originalExtent(matchedUTF16: 4, in: String(text.dropFirst())), 4)
    }
}

final class PreparedFuriganaTests: XCTestCase {
    @MainActor func testPreparesWholeTrackAndImmediateSeekKeepsCompleteReadings() async throws {
        let track = try SubtitleTrack(data: Data("1\n00:00:01,000 --> 00:00:02,000\n日本語\n\n2\n00:30:00,000 --> 00:30:02,000\n𠮷野家(よしのや)へ".utf8), filename: "test.srt")
        let prepared = PreparedFurigana()
        // A distant seek before the background preparation starts must already include ruby.
        let immediate = prepared.tokens(for: track.cues[1])
        XCTAssertTrue(immediate.contains { $0.surface == "𠮷野家" && $0.reading == "よしのや" })
        await prepared.prepare(track.cues)
        XCTAssertEqual(prepared.count, track.cues.count)
        XCTAssertEqual(prepared.tokens(for: track.cues[1]), immediate)
        XCTAssertEqual(prepared.tokens(for: track.cues[0]), Furigana.tokens(track.cues[0].text))
    }
    @MainActor func testChangedExplicitReadingsAndClearedPreparationCannotReuseStaleTokens() async {
        let old = SubtitleCue(start: 1, end: 2, text: "日本", readings: [.init(offset: 0, surface: "日本", reading: "にほん")])
        let revised = SubtitleCue(start: 1, end: 2, text: "日本", readings: [.init(offset: 0, surface: "日本", reading: "にっぽん")])
        XCTAssertEqual(old.id, revised.id, "Reading-only revisions share a cue ID")
        let prepared = PreparedFurigana()
        await prepared.prepare([old])
        XCTAssertEqual(prepared.tokens(for: revised).first?.reading, "にっぽん")
        let pending = Task { await prepared.prepare(Array(repeating: old, count: 2000)) }
        await Task.yield()
        prepared.clear(); pending.cancel()
        await prepared.prepare([revised])
        await pending.value
        XCTAssertEqual(prepared.count, 1)
        XCTAssertEqual(prepared.tokens(for: revised).first?.reading, "にっぽん")
        prepared.clear()
        XCTAssertEqual(prepared.count, 0)
    }
}
