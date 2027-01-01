import XCTest
@testable import ViewerCore

final class SubtitleIntroTests: XCTestCase {
    private func cue(_ start: Double, _ end: Double, _ text: String) -> SubtitleCue {
        SubtitleCue(start: start, end: end, text: text)
    }

    private func pair(start: Double = 30, length: Double = 90, open: String = "♪～", close: String = "～♪") -> [SubtitleCue] {
        [cue(start, start + 5, open), cue(start + length - 5, start + length, close),
         cue(start + length, start + length + 5, "おはよう。"), cue(1090, 1100, "また明日。")]
    }

    func testPairedBroadcastMarkersInJapaneseSRTAndWebVTT() throws {
        for (format, header, decimal) in [("srt", "", ","), ("vtt", "WEBVTT\n\n", ".")] {
            let srt = """
            1
            00:00:00,400 --> 00:00:05,100
            ♪～

            2
            00:01:25,700 --> 00:01:29,900
            ～♪

            3
            00:01:30,500 --> 00:01:32,300
            ええ。

            4
            00:19:59,000 --> 00:20:00,000
            またね。
            """
            let track = try SubtitleTrack(data: Data((header + srt.replacingOccurrences(of: ",", with: decimal)).utf8),
                                          filename: "episode." + format)
            let intro = try XCTUnwrap(track.intro)
            XCTAssertEqual(intro.start, 0.4, accuracy: 0.001)
            XCTAssertEqual(intro.end, 89.9, accuracy: 0.001)
            XCTAssertTrue(track.active(at: 45).isEmpty)
            XCTAssertEqual(intro.target(at: 45, delay: 0, duration: 1200), intro.end)
        }
    }

    func testMarkerVariantsAndEarlyLateBoundaries() throws {
        for note in ["♪", "♫", "♬", "♩", "🎵", "🎶", "♪\u{fe0f}"] {
            for wave in ["〜", "～", "~", "～～"] {
                let inputs = pair(start: 475, open: " \(note) \(wave) ", close: "\(wave)　\(note)")
                let intro = try XCTUnwrap(SubtitleIntro(cues: inputs))
                XCTAssertEqual(intro.target(at: 475, delay: 0, duration: 1200), 565)
                XCTAssertNil(intro.target(at: 475, delay: 0, duration: 900))
            }
        }
        for n in [70.0, 76.5, 90, 104.4, 110] { XCTAssertNotNil(SubtitleIntro(cues: pair(length: n))) }
        for n in [12.0, 52, 69.999, 110.001, 300] { XCTAssertNil(SubtitleIntro(cues: pair(length: n))) }
        XCTAssertNil(SubtitleIntro(cues: pair(start: 480.001)))
        XCTAssertNotNil(SubtitleIntro(cues: pair(start: 480)))
    }

    func testDelayOnlyAppliedOnceAndSkipExpiresAtExactEnd() throws {
        let intro = try XCTUnwrap(SubtitleIntro(cues: pair()))
        for i in -300...300 {
            let delay = Double(i) / 10
            let begin = 30 + delay, end = 120 + delay
            XCTAssertNil(intro.target(at: begin - 0.001, delay: delay, duration: 1200))
            for position in [begin, begin + 3, begin + 45, end - 0.001] {
                XCTAssertEqual(intro.target(at: position, delay: delay, duration: 1200), end)
            }
            XCTAssertNil(intro.target(at: end, delay: delay, duration: 1200))
            XCTAssertNil(intro.target(at: end + 0.001, delay: delay, duration: 1200))
        }
    }

    func testRejectsDialogueSongsCreditsMissingMarkersAndOverlaps() {
        let valid = pair()
        let open = valid[0], close = valid[1], last = valid.last!
        for inputs in [[], [open], [open, close], [open, last], [close, last],
                       [open, cue(45, 50, "会話"), close, last],
                       [cue(1, 33, "看板"), cue(15, 20, "はい"), open, close, last],
                       [open, close, cue(118, 126, "はい"), last],
                       [open, close, cue(121, 126, "短い動画")],
                       [open, close, cue(991, 1001, "♪")],
                       [cue(30, 89, "♪～"), close, last],
                       pair(open: "物音♪～"), pair(close: "～♪ つづく"), pair(open: "♪"),
                       pair(close: "♪～"), pair(open: "～♪"), pair(open: "音楽"), pair(start: 950)] {
            XCTAssertNil(SubtitleIntro(cues: inputs))
        }
        // Unrelated sounds before a real opening should not block it.
        XCTAssertNotNil(SubtitleIntro(cues: [cue(2, 4, "♪～"), cue(6, 9, "～♪")] + valid))
    }

    func testWrongMovieInvalidClocksAndExtremeDelaysNeverProduceOffers() throws {
        let intro = try XCTUnwrap(SubtitleIntro(cues: pair()))
        for bad in [Double.nan, .infinity, -.infinity] {
            XCTAssertNil(intro.target(at: bad, delay: 0, duration: 1200))
            XCTAssertNil(intro.target(at: 55, delay: bad, duration: 1200))
            XCTAssertNil(intro.target(at: 55, delay: 0, duration: bad))
        }
        for n in [0.0, 12, 150, 179.999] { XCTAssertNil(intro.target(at: 34, delay: 0, duration: n)) }
        XCTAssertNil(intro.target(at: 650, delay: 600, duration: 1200))
        XCTAssertNil(intro.target(at: 1, delay: -100, duration: 1200))
        let mismatched = try XCTUnwrap(SubtitleIntro(cues: Array(pair().prefix(2)) + [cue(9999, 10000, "はい")]))
        XCTAssertNil(mismatched.target(at: 42, delay: 0, duration: 1200))
    }
}
