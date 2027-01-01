import XCTest
import WebKit
import CoreGraphics
import SwiftUI
@testable import Sui_Manga

nonisolated final class PopupCardStyleTests: XCTestCase {
    @MainActor private func checkPopup(_ body: String) async throws {
        func asset(_ name: String, _ ext: String) throws -> String {
            let url = try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: ext))
            return try String(contentsOf: url, encoding: .utf8)
        }
        let css = PopupWebView.sharedPopup["style"]!
        let popupJs = try asset("furigana", "js") + "\n" + PopupWebView.popupJs
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 360))
        let checked = try await web.callAsyncJavaScript("""
        const style = document.createElement('style');
        style.textContent = css;
        document.head.appendChild(style);
        const script = document.createElement('script');
        script.textContent = popupJs;
        document.head.appendChild(script);
        \(body)
        return true;
        """, arguments: ["css": css, "popupJs": popupJs], in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(checked, true)
    }

    @MainActor func testFirstFrameContainsTheWordAndItsFirstDefinition() async throws {
        try await checkPopup("""
        document.body.innerHTML = '<div id="entries-container"></div>';
        window.webkit = {messageHandlers: {duplicateCheck: {postMessage: async () => false}}};
        const frames = [];
        window.requestAnimationFrame = callback => { frames.push(callback); return frames.length; };
        window.entryCount = 1;
        window.lookupEntries = [{ expression: '聞く', reading: 'きく', rules: [], frequencies: [], pitches: [],
            glossaries: [{dictionary: 'constructor', content: 'to listen'}, {dictionary: 'Second', content: 'to ask'}] }];
        window.renderPopup();
        await Promise.resolve();
        const container = document.getElementById('entries-container');
        const glossary = () => [...container.querySelectorAll('.glossary-content')].map(node => node.textContent);
        if (!container.querySelector('.expression rt') || JSON.stringify(glossary()) !== '["to listen"]')
            throw new Error('Incomplete first frame: ' + container.textContent);
        frames.splice(0).forEach(callback => callback(0));
        await Promise.resolve();
        if (JSON.stringify(glossary()) !== '["to listen","to ask"]')
            throw new Error('Second dictionary did not arrive in order: ' + container.textContent);
        """)
    }

    @MainActor func testLinkCallbacksStartingInReverseOrderKeepTheNewestTap() async {
        let started = expectation(description: "Newest tap reached native code first")
        var pending: CheckedContinuation<Void, Never>?
        let popup = PopupWebView(content: "", position: .zero, clearSelection: false, onLookupRedirect: { word in
            if word == "新" {
                await withCheckedContinuation { pending = $0; started.fulfill() }
            }
            return [["expression": word]]
        })
        let bridge = popup.makeCoordinator()
        let newest = Task { @MainActor in
            await bridge.lookupLink("新").first?["expression"] as? String
        }
        await fulfillment(of: [started], timeout: 3)
        guard let pending else { newest.cancel(); return }
        // Simulate the earlier link's native callback being scheduled second.
        // JS already rejects its reply by tap number. It must not cancel 新 too.
        _ = await bridge.lookupLink("旧")
        pending.resume()
        let reply = await newest.value
        XCTAssertEqual(reply, "新")
    }

    @MainActor func testNestedLookupPaintsAtomicallyAndResumesInterruptedHistory() async throws {
        func entry(_ word: String) -> [String: Any] {
            ["expression": word, "reading": word, "rules": [], "frequencies": [], "pitches": [],
             "glossaries": [["dictionary": "First", "content": "Definition of " + word],
                            ["dictionary": "Second", "content": "Another definition"]]]
        }
        let previous = "旧</script>", next = "新"
        var reportedContent = false
        let popup = PopupWebView(content: #"<div id="entries-container"></div>"#, position: .zero,
                                 clearSelection: false, lookupEntries: [entry(previous)],
                                 onFirstContent: { reportedContent = true },
                                 onLookupRedirect: { query in
                                     // The earlier request deliberately finishes after the selected word.
                                     try? await Task.sleep(for: .milliseconds(query == next ? 160 : 300))
                                     return [entry(query), entry("続き")]
                                 })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let started = ProcessInfo.processInfo.systemUptime
        window.rootViewController = UIHostingController(rootView: popup)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func findWebView(_ view: UIView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view.subviews.lazy.compactMap { findWebView($0) }.first
        }
        var webView: WKWebView?
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while ContinuousClock.now < deadline {
            if reportedContent, let web = findWebView(window),
               (try? await web.evaluateJavaScript("document.querySelector('.glossary-content')?.innerText") as? String) == "Definition of " + previous {
                webView = web
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let web = try XCTUnwrap(webView, "The actual popup never showed its first definition")
        let firstContentMS = (ProcessInfo.processInfo.systemUptime - started) * 1000
        let result = try await web.callAsyncJavaScript("""
        const container = document.getElementById('entries-container');
        const head = () => container.querySelector('.expression')?.textContent;
        const definition = () => container.querySelector('.glossary-content')?.innerText;
        const readable = () => Boolean(head() && definition() === 'Definition of ' + head());
        const frame = () => new Promise(resolve => requestAnimationFrame(resolve));
        let samples = 0, empty = 0, monitoring = true;
        const sample = () => {
            samples++;
            if (!readable() || ![previous, next].includes(head())) empty++;
            if (monitoring) requestAnimationFrame(sample);
        };
        requestAnimationFrame(sample);
        const follow = query => {
            const link = document.createElement('a');
            configureGlossaryLink(link, 'a', {href: '?query=' + query}, false);
            return link.onclick(new Event('click'));
        };
        const stale = follow('遅い');
        const before = performance.now();
        await follow(next);
        const nestedMS = performance.now() - before;
        if (head() !== next || !readable()) throw new Error('Blank or mixed card on WK bridge reply');
        if (container.querySelectorAll('.entry').length !== 1) throw new Error('Expected to interrupt an unfinished render');
        window.navigateBack();
        if (head() !== previous || !readable()) throw new Error('Blank or mixed Back frame');
        window.navigateForward();
        if (head() !== next || !readable()) throw new Error('Blank or mixed Forward frame');
        for (let n = 0; n < 12 && container.querySelectorAll('.glossary-content').length !== 4; n++) await frame();
        await stale;
        monitoring = false;
        if (head() !== next) throw new Error('Late old dictionary response replaced the selected word');
        if (container.querySelectorAll('.glossary-content').length !== 4) throw new Error('Missing dictionaries after Forward');
        return {samples, empty, nestedMS};
        """, arguments: ["next": next, "previous": previous], in: nil, contentWorld: .page) as? [String: NSNumber]
        let metrics = try XCTUnwrap(result)
        XCTAssertGreaterThanOrEqual(metrics["samples"]?.intValue ?? 0, 2)
        XCTAssertEqual(metrics["empty"]?.intValue, 0)
        print("SUI_WK_POPUP first_content_ms=\(firstContentMS) nested_including_160ms_lookup_ms=\(metrics["nestedMS"] ?? 0) display_frames=\(metrics["samples"] ?? 0) unreadable_frames=\(metrics["empty"] ?? 0)")
    }

    @MainActor func testAudioAndAnkiStayInPlaceAcrossHeadwordsAndActionStates() async throws {
        try await checkPopup("""
        let reply;
        window.audioSources = ['fixture'];
        window.webkit = {messageHandlers: {duplicateCheck: {
            postMessage: () => new Promise(resolve => { reply = resolve; }),
        }}};
        const viewport = document.createElement('div');
        viewport.style.width = '250px';
        document.body.appendChild(viewport);
        for (const fontScale of [1, 1.5]) {
            viewport.style.setProperty('--hoshi-popup-font-scale', fontScale);
            let first;
            for (const [expression, reading] of [
                ['かな', 'かな'], ['聞く', 'きく'], ['国際連合', 'こくさいれんごう'],
                ['あいうえお'.repeat(9), ''], ['W'.repeat(30), ''],
            ]) {
                const entry = {expression, reading, frequencies: [], pitches: [], rules: [], glossaries: []};
                const header = createEntryHeader(entry, 0);
                viewport.replaceChildren(header);
                const audio = header.querySelector('.audio-button'), mine = header.querySelector('.mine-button');
                const bounds = () => [audio, mine].map(button => {
                    const rect = button.getBoundingClientRect(), parent = header.getBoundingClientRect();
                    return [parent.right - rect.right, rect.top - parent.top, rect.width, rect.height];
                });
                const before = bounds();
                if (before[1][0] !== 0 || before[0][1] !== 4 || before[1][1] !== 4)
                    throw new Error('Actions outside upper right corner of ' + expression + ': ' + JSON.stringify(before));
                first ??= JSON.stringify(before);
                if (JSON.stringify(before) !== first) throw new Error('Actions moved for ' + expression);
                reply(true);
                await Promise.resolve();
                if (!mine.classList.contains('duplicate')) throw new Error('Missing duplicate fixture response');
                showAudioError(audio);
                if (JSON.stringify(bounds()) !== first) throw new Error('Action state moved buttons for ' + expression);
            }
        }
        """)
    }

    @MainActor func testMiningKeepsTheTappedWordsSoundAcrossLookups() async throws {
        try await checkPopup("""
        window.lookupEntries = [{glossaries: []}];
        window.needsAudio = true;
        window.audioSources = ['https://example.test/{term}'];
        let finish, note;
        window.fetch = () => new Promise(resolve => { finish = resolve; });
        window.webkit = {messageHandlers: {mineEntry: {postMessage: async data => { note = data; }}}};
        selectedDictionaries[0] = {name: 'First'};
        const mining = mineEntry('猫', 'ねこ', [], [], [], '猫', 0, '');
        // A dictionary link opens a new lookup at the same index while the first audio source is busy.
        audioUrls = {0: 'dog.mp3'};
        selectedDictionaries = {0: {name: 'Second'}};
        finish({json: async () => ({type: 'audioSourceList', audioSources: [{url:'https://example.test/cat.mp3'}]})});
        await mining;
        if (note.audio !== 'https://example.test/cat.mp3' || note.selectedDictionary !== 'First' || audioUrls[0] !== 'dog.mp3')
            throw new Error('The new lookup changed a pending card');
        """)
    }

    @MainActor func testMiningUnconfirmedOrRejectedSavesCanBeRetried() async throws {
        try await checkPopup("""
        const entry = {expression: '猫', reading: 'ねこ', matched: '猫', rules: [], frequencies: [], pitches: [], glossaries: []};
        window.lookupEntries = [entry];
        let saves = 0;
        window.webkit = {messageHandlers: {
            duplicateCheck: {postMessage: async () => { throw new Error('No duplicate reply'); }},
            mineEntry: {postMessage: async () => {
                saves++;
                if (saves === 1) return {added: false, pending: false};
                if (saves === 2) throw new Error('No bridge reply');
                if (saves === 3) return {added: false, pictureFailed: true};
                return {added: true};
            }},
        }};
        const header = createEntryHeader(entry, 0);
        document.body.append(header);
        const button = header.querySelector('.mine-button');
        await Promise.resolve();
        if (button.disabled) throw new Error('Initial duplicate check blocked the button');
        for (const attempt of [1, 2]) {
            const save = button.onclick();
            button.click();
            await save;
            if (saves !== attempt || button.disabled || button.textContent !== '+' ||
                document.querySelector('[role=alert]')?.textContent !== 'Save not confirmed')
                throw new Error('A failed save should explain the problem and allow one retry');
        }
        await button.onclick();
        if (saves !== 3 || button.disabled || !document.querySelector('[role=alert]')?.textContent.includes('video frame'))
            throw new Error('A missing screenshot should explain how to retry');
        await button.onclick();
        if (saves !== 4 || !button.disabled || button.textContent !== '✓' || document.querySelector('[role=alert]'))
            throw new Error('Retry success should clear the warning and block duplicate saves');
        """)
    }

    @MainActor func testMiningWaitsForTheMatchingAnkiMobileCallbackEvenAfterTimeout() async throws {
        try await checkPopup("""
        const entry = {expression: '猫', reading: 'ねこ', matched: '猫', rules: [], frequencies: [], pitches: [], glossaries: []};
        window.lookupEntries = [entry];
        window.allowDupes = true;
        let timeout, checks = 0;
        const drafts = [];
        window.setTimeout = callback => { timeout = callback; };
        window.webkit = {messageHandlers: {
            duplicateCheck: {postMessage: async () => { checks++; return true; }},
            mineEntry: {postMessage: async note => { drafts.push(note.mobileDraft); return {pending: true}; }},
        }};
        const header = createEntryHeader(entry, 0);
        document.body.append(header);
        const button = header.querySelector('.mine-button');
        await Promise.resolve();
        await button.onclick();
        if (!button.disabled || checks !== 1 || document.querySelector('[role=alert]'))
            throw new Error('Opening AnkiMobile should wait for a callback');
        await timeout();
        if (checks !== 1 || button.disabled || button.textContent !== '+' || !document.querySelector('[role=alert]'))
            throw new Error('A previous copy cannot confirm a new draft');
        await button.onclick();
        if (!drafts[0] || !drafts[1] || drafts[0] === drafts[1]) throw new Error('Missing unique callback IDs');
        window.confirmAnkiDraft(drafts[0]);
        if (!button.disabled || button.textContent !== '…' || button.getAttribute('aria-label') !== 'Saving to Anki')
            throw new Error('Old callback confirmed a retry');
        timeout();
        window.confirmAnkiDraft(drafts[1]);
        if (button.disabled || button.textContent !== '✓' || document.querySelector('[role=alert]'))
            throw new Error('A late AnkiMobile save should clear the warning');
        window.allowDupes = false;
        await button.onclick();
        window.confirmAnkiDraft(drafts[2]);
        timeout();
        if (!button.disabled || button.textContent !== '✓' || document.querySelector('[role=alert]'))
            throw new Error('A timeout cannot undo a confirmed save');
        """)
    }

    @MainActor func testLookupBatchesDuplicateChecksAcrossPaintsAndRepeatedWords() async throws {
        try await checkPopup("""
        document.body.innerHTML = '<div id="entries-container"></div>';
        window.lookupEntries = ['空', '雨', '空'].map(expression => ({
            expression, reading: '', matched: expression, rules: [], pitches: [], frequencies: [], glossaries: []
        }));
        window.canMine = window.useAnkiConnect = true;
        const frames = [];
        window.requestAnimationFrame = callback => frames.push(callback);
        let requests = [];
        window.webkit = {messageHandlers: {duplicateCheck: {postMessage: async words => {
            requests.push(words); return ['空'];
        }}}};
        window.renderPopup();
        // The offscreen test view doesn't receive display-link callbacks.
        for (let i = 0; i < 8; i++) {
            frames.splice(0).forEach(callback => callback(0));
            await Promise.resolve();
        }
        if (JSON.stringify(requests) !== '[["空","雨"]]') throw new Error(JSON.stringify(requests));
        const states = Array.from(document.querySelectorAll('.mine-button'), button => button.textContent);
        if (states.join('') !== '✓+✓') throw new Error('Duplicate mapped to the wrong result ' + states);
        """)
    }

    @MainActor func testPronunciationButtonCanSpeakWithoutAnyAudioSources() async throws {
        try await checkPopup("""
        const entry = {expression: '生物', reading: 'なまもの', matched: '生物', rules: [], frequencies: [], pitches: [], glossaries: []};
        window.audioSources = [];
        let sent;
        window.webkit = {messageHandlers: {
            duplicateCheck: {postMessage: async () => false},
            pronounce: {postMessage: async body => { sent = body; return true; }},
        }};
        const button = createEntryHeader(entry, 0).querySelector('.audio-button');
        if (button.getAttribute('aria-label') !== 'Play pronunciation for 生物') throw new Error('Missing accessible name');
        await button.onclick();
        if (sent?.expression !== '生物' || sent.reading !== 'なまもの' || sent.audio) throw new Error('Wrong dictionary reading');
        """)
    }

    /// Finding a recording can take seconds, and a sentence played meanwhile must silence it. The
    /// app is told about the tap first and gets that moment back with the recording.
    @MainActor func testPronunciationIsAskedForWhenTheButtonIsTapped() async throws {
        try await checkPopup("""
        const entry = {expression: '猫', reading: 'ねこ', matched: '猫', rules: [], frequencies: [], pitches: [], glossaries: []};
        const log = [];
        window.audioSources = ['https://audio.invalid/{term}'];
        window.fetch = async () => { log.push('fetch'); return {json: async () => ({type: 'audioSourceList', audioSources: [{url: 'https://audio.invalid/a.mp3'}]})}; };
        window.webkit = {messageHandlers: {
            duplicateCheck: {postMessage: async () => false},
            pronounce: {postMessage: async body => { log.push(body.asked ? 'asked' : 'play ' + body.silences); return body.asked ? '7' : true; }},
        }};
        await createEntryHeader(entry, 0).querySelector('.audio-button').onclick();
        if (log.join() !== 'asked,fetch,play 7') throw new Error(log.join());
        """)
    }

    @MainActor func testMiningReportsMissingSoundWithoutAPlaybackButton() async throws {
        try await checkPopup("""
        const entry = {expression: '猫', reading: 'ねこ', matched: '猫', rules: [], frequencies: [], pitches: [], glossaries: []};
        window.lookupEntries = [entry];
        window.audioSources = [];
        window.webkit = {messageHandlers: {
            duplicateCheck: {postMessage: async () => false},
            mineEntry: {postMessage: async () => ({added: true, lacksAudio: true})},
        }};
        const header = createEntryHeader(entry, 0);
        const button = header.querySelector('.mine-button');
        await Promise.resolve();
        await button.onclick();
        if (!header.querySelector('[role=status]')?.textContent.includes('audio'))
            throw new Error('No warning for a missing audiobook clip');
        // A mixed first field can pass an expression-only duplicate check even after a successful add.
        if (button.textContent !== '✓' || !button.disabled)
            throw new Error('Anki confirmed the card but it can still be added again');
        """)
    }

    @MainActor func testMiningSkipsAnInvalidAudioSourceAndFallsBackToTheWord() async throws {
        try await checkPopup("""
        let request = '';
        window.audioSources = ['https://example.test/{reading}'];
        window.fetch = async url => {
            request = decodeURIComponent(url);
            return {json: async () => ({type: 'audioSourceList', audioSources: [{url:42}, {url:'https://example.test/word.mp3'}]})};
        };
        const audio = await fetchAudioUrl('かな', '');
        if (audio !== 'https://example.test/word.mp3' || !request.includes(encodeURIComponent('かな')))
            throw new Error('Missing playback for a kana-only word');
        """)
    }

    /// The button did nothing at all while no deck and note type had been fetched from Anki.
    @MainActor func testAddingACardIsOfferedOnlyOnceAnkiIsSetUp() async throws {
        try await checkPopup("""
        let asked = 0;
        window.webkit = {messageHandlers: {duplicateCheck: {postMessage: async () => { asked++; return false; }}}};
        const entry = {expression: '聞く', reading: 'きく', frequencies: [], pitches: [], rules: [], glossaries: []};
        for (const [canMine, buttons] of [[false, 0], [true, 1]]) {
            window.canMine = canMine;
            const shown = createEntryHeader(entry, 0).querySelectorAll('.mine-button').length;
            if (shown !== buttons || asked !== buttons) throw new Error(`canMine ${canMine}: ${shown} buttons, ${asked} questions`);
        }
        """)
        let anki = AnkiManager.shared, saved = (anki.selectedDeck, anki.selectedNoteType)
        defer { (anki.selectedDeck, anki.selectedNoteType) = saved }
        for (deck, note, ready) in [(nil, nil, false), ("Japanese", nil, false), ("Japanese", "Basic", true)] as [(String?, String?, Bool)] {
            (anki.selectedDeck, anki.selectedNoteType) = (deck, note)
            XCTAssertEqual(anki.canAddNotes, ready)
        }
    }

    @MainActor func testMangaCardStaysOnItsSideUsingTheGlyphWhenTheBubbleIsWide() {
        let bubble = CGRect(x: 50, y: 180, width: 305, height: 80)
        let glyph = CGRect(x: 100, y: 200, width: 20, height: 22)
        let screen = CGSize(width: 390, height: 800)
        let layout = PopupLayout(selectionRect: bubble, screenSize: screen, maxWidth: 240, maxHeight: 170,
                                 isVertical: false, isFullWidth: false, mangaBubbleRect: bubble,
                                 mangaGlyphRect: glyph, mangaLookupOnRight: true)
        XCTAssertEqual(layout.frame.minX, screen.width / 2)
        XCTAssertGreaterThanOrEqual(layout.frame.width, 120)
        XCTAssertEqual(layout.frame.minY, glyph.minY)
    }

    @MainActor func testFullWidthOverridesMangaSidePlacement() {
        let bubble = CGRect(x: 120, y: 180, width: 70, height: 70)
        let screen = CGSize(width: 390, height: 800)
        let layout = PopupLayout(selectionRect: bubble, screenSize: screen, maxWidth: 240, maxHeight: 170,
                                 isVertical: false, isFullWidth: true, bottomInset: 20, mangaBubbleRect: bubble)
        XCTAssertEqual(layout.frame.width, 378)
        XCTAssertEqual(layout.frame.maxY, 774)
    }

    @MainActor func testDictionaryNearPageBottomKeepsItsHeightAboveTheSelection() {
        let bubble = CGRect(x: 30, y: 690, width: 330, height: 95)
        let screen = CGSize(width: 390, height: 800)
        for vertical in [false, true] {
            let layout = PopupLayout(selectionRect: bubble, screenSize: screen, maxWidth: 240, maxHeight: 170,
                                     isVertical: vertical, isFullWidth: false, topInset: 24, bottomInset: 10)
            XCTAssertEqual(layout.frame.height, 240, accuracy: 0.1)
            XCTAssertEqual(layout.frame.maxY, bubble.minY - 4, accuracy: 0.1)
        }
    }

    @MainActor func testUnsetControlsKeepResponsiveDefaultsAndOverridesStayInsideViewport() throws {
        let style = PopupCardStyle(fontScale: 1.5)
        XCTAssertEqual(style.size(defaults: CGSize(width: 240, height: 330), available: CGSize(width: 1032, height: 1376)), CGSize(width: 240, height: 330))
        XCTAssertNil(style.width)
        let bounded = PopupCardStyle(width: 900, height: 1500).size(defaults: .zero, available: CGSize(width: 402, height: 874), margin: 16)
        XCTAssertEqual(bounded, CGSize(width: 370, height: 842))
        XCTAssertEqual(try JSONDecoder().decode(PopupCardStyle.self, from: JSONEncoder().encode(style)), style)
    }
    @MainActor func testTranslationDefaultsStayResponsiveAcrossPhoneAndTabletViewports() {
        let phone = CGSize(width: 402, height: 874)
        let phoneDefaults = PopupCardGeometry.translationDefaults(in: phone, isPad: false)
        XCTAssertEqual(phoneDefaults.width, 520)
        XCTAssertEqual(phoneDefaults.height, phone.height * 0.78, accuracy: 0.001)
        let phoneCard = PopupCardStyle().size(defaults: phoneDefaults, available: phone, margin: 16)
        XCTAssertEqual(phoneCard.width, 370)
        XCTAssertEqual(phoneCard.height, phoneDefaults.height, accuracy: 0.001)

        let tablet = CGSize(width: 1032, height: 1376)
        let tabletDefaults = PopupCardGeometry.translationDefaults(in: tablet, isPad: true)
        XCTAssertEqual(tabletDefaults.width, 680)
        XCTAssertEqual(tabletDefaults.height, tablet.height * 0.84, accuracy: 0.001)
        let tabletCard = PopupCardStyle().size(defaults: tabletDefaults, available: tablet, margin: 36)
        XCTAssertEqual(tabletCard, tabletDefaults)
    }
    @MainActor func testTranslationCardsClampSmallWindowsAndAllowExplicitSizes() {
        // Landscape and split-view can be smaller than the responsive minimum height.
        for (viewport, isPad, margin) in [(CGSize(width: 300, height: 200), false, CGFloat(16)),
                                          (CGSize(width: 320, height: 400), true, CGFloat(36))] {
            let defaults = PopupCardGeometry.translationDefaults(in: viewport, isPad: isPad)
            let card = PopupCardStyle().size(defaults: defaults, available: viewport, margin: margin)
            XCTAssertGreaterThan(card.width, 0)
            XCTAssertGreaterThan(card.height, 0)
            XCTAssertLessThanOrEqual(card.width, viewport.width - 2 * margin)
            XCTAssertLessThanOrEqual(card.height, viewport.height - 2 * margin)
        }
        let viewport = CGSize(width: 1032, height: 1376)
        let defaults = PopupCardGeometry.translationDefaults(in: viewport, isPad: true)
        let chosen = PopupCardStyle(width: 300, height: 240).size(defaults: defaults, available: viewport, margin: 36)
        XCTAssertEqual(chosen, CGSize(width: 300, height: 240), "An explicit size overrides the responsive floor.")
        let oversized = PopupCardStyle(width: 1600, height: 2000).size(defaults: defaults, available: viewport, margin: 36)
        XCTAssertEqual(oversized, CGSize(width: 960, height: 1304))
    }
    @MainActor func testExplicitHeightOverridesLegacyFloorWithoutChangingDefaults() {
        let base = PopupLayout(selectionRect: CGRect(x: 10, y: 10, width: 40, height: 20), screenSize: CGSize(width: 1032, height: 1376), maxWidth: 240, maxHeight: 170, isVertical: false, isFullWidth: false, preferTallPopup: true)
        XCTAssertEqual(base.width, 240)
        XCTAssertEqual(base.height, 1376 * 0.32, accuracy: 0.001)
        var explicit = base
        explicit.customHeight = true
        XCTAssertEqual(explicit.height, 170)
        XCTAssertEqual(PopupCardStyle(scale: .infinity, fontScale: 99).normalized, PopupCardStyle(fontScale: 3))
    }

    /// The settings page offers sizes for the window it is in, also after a fold, a rotation or a
    /// resized iPad window changes it. The preview is drawn at the card's real size.
    @MainActor func testPopupCardSettingsFollowTheWindow() async throws {
        let settings: [String: Any?] = ["popupWidth": 320, "popupHeight": 250, "popupFullWidth": false, "dictionaryCardStyle": nil]
        let saved = settings.keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            previous?.makeKeyAndVisible()
            for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) }
            // It would otherwise write these sizes back at the next launch.
            ReaderPreferencesStore.shared.reset()
        }
        for (key, value) in settings { UserDefaults.standard.set(value, forKey: key) }
        ReaderPreferencesStore.shared.reset()
        let config = UserConfig()
        func open() { window.rootViewController = UIHostingController(rootView: NavigationStack { PopupCardsView(userConfig: config) }.environment(config)) }
        func previewSize() -> CGSize? {
            func webView(in view: UIView) -> WKWebView? {
                (view as? WKWebView) ?? view.subviews.lazy.compactMap(webView(in:)).first
            }
            return webView(in: window)?.bounds.size
        }
        /// The preview's size once it has stopped changing.
        func settled() async throws -> CGSize {
            try await Task.sleep(for: .milliseconds(700))
            return try XCTUnwrap(previewSize())
        }
        let unfolded = CGRect(x: 0, y: 0, width: 669, height: 951), folded = CGRect(x: 0, y: 0, width: 300, height: 420)
        window.frame = unfolded
        open()
        window.makeKeyAndVisible()
        let large = try await settled()
        window.frame = folded
        let afterFold = try await settled()
        open()
        let fresh = try await settled()
        XCTAssertLessThan(fresh.height, large.height, "the two windows must call for different cards")
        XCTAssertEqual(afterFold.width, fresh.width, accuracy: 0.5)
        XCTAssertEqual(afterFold.height, fresh.height, accuracy: 0.5)
        window.frame = unfolded
        let afterUnfold = try await settled()
        XCTAssertEqual(afterUnfold.width, large.width, accuracy: 0.5)
        XCTAssertEqual(afterUnfold.height, large.height, accuracy: 0.5)

        config.dictionaryCard = PopupCardStyle(width: 180)
        let custom = try await settled()
        XCTAssertEqual(custom.width, 180, accuracy: 0.5)
        config.popupFullWidth = true
        let full = try await settled()
        XCTAssertEqual(full.width, 600, accuracy: 0.5)
        window.frame = folded
        let compactFull = try await settled()
        XCTAssertEqual(compactFull.width, folded.width - 12, accuracy: 0.5)
        config.popupFullWidth = false
        let restored = try await settled()
        XCTAssertEqual(restored.width, custom.width, accuracy: 0.5)
        XCTAssertEqual(config.dictionaryCard.width, 180)
    }

    @MainActor func testDuoFoldedAndUnfoldedPopupGeometry() {
        let foldedDuo = CGSize(width: 466, height: 678)
        let unfoldedDuoLandscape = CGSize(width: 951, height: 669)
        let unfoldedDuoPortrait = CGSize(width: 669, height: 951)

        XCTAssertFalse(PopupCardGeometry.isExpandedCanvas(size: foldedDuo))
        XCTAssertTrue(PopupCardGeometry.isExpandedCanvas(size: unfoldedDuoLandscape))
        XCTAssertTrue(PopupCardGeometry.isExpandedCanvas(size: unfoldedDuoPortrait))

        // Full-width dictionary cards stay centered and capped at 600pt on unfolded Duo instead
        // of stretching across 939pt, while keeping full width on folded Duo (466pt).
        let foldedFull = PopupLayout(
            selectionRect: CGRect(x: 40, y: 120, width: 60, height: 24),
            screenSize: foldedDuo, maxWidth: 240, maxHeight: 170,
            isVertical: false, isFullWidth: true, topInset: 59, bottomInset: 34
        )
        XCTAssertEqual(foldedFull.frame.width, foldedDuo.width - 12, accuracy: 0.1)
        XCTAssertEqual(foldedFull.frame.midX, foldedDuo.width / 2, accuracy: 0.1)

        let unfoldedFull = PopupLayout(
            selectionRect: CGRect(x: 100, y: 120, width: 60, height: 24),
            screenSize: unfoldedDuoLandscape, maxWidth: 240, maxHeight: 170,
            isVertical: false, isFullWidth: true, topInset: 24, bottomInset: 20, preferTallPopup: true
        )
        XCTAssertEqual(unfoldedFull.frame.width, 600, accuracy: 0.1)
        XCTAssertEqual(unfoldedFull.frame.midX, unfoldedDuoLandscape.width / 2, accuracy: 0.1)
        XCTAssertLessThanOrEqual(unfoldedFull.frame.maxY, unfoldedDuoLandscape.height - 20)
        XCTAssertGreaterThanOrEqual(unfoldedFull.frame.minY, 24)

        // Transient zero-size frame during display transitions never yields negative width/height.
        let transient = PopupLayout(
            selectionRect: .zero, screenSize: .zero, maxWidth: 240, maxHeight: 170,
            isVertical: false, isFullWidth: true
        )
        XCTAssertGreaterThanOrEqual(transient.frame.width, 1)
        XCTAssertGreaterThanOrEqual(transient.frame.height, 1)
    }
}
