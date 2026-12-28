import XCTest
import WebKit
@testable import ViewerCore

final class SubtitleTapTests: XCTestCase {
    func testInteractiveOffsetsKeepOriginalRubyAndDoNotLeakIntoMiningHTML() {
        let tokens = [
            RubyToken(surface: "𠮷田", reading: "よしだ", offset: 0),
            RubyToken(surface: "か\u{3099}<&", reading: nil, offset: 8)
        ]
        let html = Furigana.html(tokens, showReadings: true, interactive: true)
        XCTAssertTrue(html.contains(#"<ruby><span data-char="0">𠮷</span><span data-char="2">田</span><rt>よしだ</rt></ruby>"#))
        XCTAssertTrue(html.contains(#"<span data-char="10">&lt;</span><span data-char="11">&amp;</span>"#))
        XCTAssertFalse(html.contains(#"data-char="9""#))
        XCTAssertEqual(Furigana.html(tokens, showReadings: true),
                       "<span data-offset=\"0\"><ruby>𠮷田<rt>よしだ</rt></ruby></span><span data-offset=\"8\">か\u{3099}&lt;&amp;</span>")
    }

    @MainActor func testIgnoredTapsPreservePendingAndReloadedHighlights() async throws {
        let tokens = Furigana.tokens("彼。  次")
        let html = Furigana.html(tokens, showReadings: true, interactive: true) { !"。 ".contains($0) }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        let requests = try await web.callAsyncJavaScript("""
        document.body.innerHTML = '<div id="subtitle">' + html + '</div>';
        const taps = [];
        window.webkit = {messageHandlers: {lookup: {postMessage: body => taps.push(body.offset)}}};
        \(Furigana.subtitleTapScript)
        const at = position => document.querySelector('[data-char="' + position + '"]');
        at(0).click();
        at(1).click();
        const revealed = window.highlightMatchedWord(1, 0, 1);
        at(2).click();
        const reloaded = window.highlightMatchedWord(1, 0, 1) && at(0).classList.contains('selected');
        at(4).click();
        const switched = !window.clearSubtitleSelection(1) && !window.highlightMatchedWord(1, 0, 1)
            && window.highlightMatchedWord(2, 4, 5) && at(4).classList.contains('selected');
        const dismissed = window.clearSubtitleSelection(2) && !document.querySelector('.selected')
            && !window.highlightMatchedWord(2, 4, 5);
        return {taps, revealed, reloaded, switched, dismissed};
        """, arguments: ["html": html], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(requests?["taps"] as? [Int], [0, 4])
        for key in ["revealed", "reloaded", "switched", "dismissed"] {
            XCTAssertEqual(requests?[key] as? Bool, true, key)
        }
    }

    @MainActor func testPartialMatchBeforeANumericSeparatorExposesTheRemainingDigits() async throws {
        for number in ["1,000", "3.5", "２．５", "１，０００"] {
            let token = RubyToken(surface: number, reading: nil, offset: 0)
            let html = Furigana.html([token], showReadings: false, interactive: true) { !".,．，".contains($0) }
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
            let taps = try await web.callAsyncJavaScript("""
            document.body.innerHTML = '<div id="subtitle">' + html + '</div>';
            const taps = [];
            window.webkit = {messageHandlers: {lookup: {postMessage: body => taps.push(body.offset)}}};
            \(Furigana.subtitleTapScript)
            const digits = document.querySelectorAll('[data-char]');
            const last = digits[digits.length - 1];
            last.click();
            window.highlightMatchedWord(1, 0, 1);
            digits[1].click();
            last.click();
            window.highlightMatchedWord(2, 2, digits.length);
            digits[0].click();
            window.highlightMatchedWord(3, 0, digits.length);
            last.click();
            return taps;
            """, arguments: ["html": html], in: nil, contentWorld: .page) as? [Int]
            XCTAssertEqual(taps, [0, 2, 0, 0], number)
        }
    }

    @MainActor func testConfirmedPartialMatchExposesNextWordWithoutSplittingTheInitialVerbTap() async throws {
        let tokens = [
            RubyToken(surface: "運び込ま", reading: "はこびこま", offset: 0, isAutomaticReading: true),
            RubyToken(surface: "はいい", reading: nil, offset: 4)
        ]
        for showReadings in [false, true] {
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
            let result = try await web.callAsyncJavaScript("""
            document.body.innerHTML = '<div id="subtitle">' + html + '</div>';
            const taps = [];
            window.webkit = {messageHandlers: {lookup: {postMessage: body => taps.push(body.offset)}}};
            \(Furigana.subtitleTapScript)
            const at = position => document.querySelector('[data-char="' + position + '"]');
            const selected = () => [...document.querySelectorAll('.selected')].map(e => e.textContent).join('');
            at(1).click();
            if (!window.highlightMatchedWord(1, 0, 4) || selected() !== '運び込ま') throw Error('Verb selection');
            at(4).click();
            if (!window.highlightMatchedWord(2, 4, 5) || selected() !== 'は') throw Error('Partial selection');
            at(5).click();
            if (window.highlightMatchedWord(2, 4, 7) || selected() !== 'は') throw Error('Stale definition');
            at(6).click();
            if (!window.highlightMatchedWord(4, 5, 7) || selected() !== 'いい') throw Error('Next word');
            return taps;
            """, arguments: ["html": Furigana.html(tokens, showReadings: showReadings, interactive: true)],
                in: nil, contentWorld: .page) as? [Int]
            XCTAssertEqual(result, [0, 4, 5, 5])
        }
    }
}
