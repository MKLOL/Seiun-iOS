import XCTest
import WebKit
import SwiftUI
@testable import Sui_Manga

nonisolated final class MangaReadabilityParityTests: XCTestCase {
    private var page: MokuroPage {
        MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
                   textBoxes: [MokuroTextBox(left: 60, top: 120, width: 160, height: 60,
                                           fontSize: 19, vertical: false, lines: ["こんにちは。"], originalFontSize: 8)])
    }
    private func config(enlarge: Bool = true, copy: Bool = false, translate: Bool = true, furigana: Bool = true,
                        amount: Int = 50, threshold: Int = 30,
                        viewport: CGSize = CGSize(width: 320, height: 640), selectionScript: String = "") -> MangaPageRenderConfig {
        MangaPageRenderConfig(backgroundCssColor: "#000", scanNonJapaneseText: false,
            viewportCssWidth: Int(viewport.width), viewportCssHeight: Int(viewport.height), singleTapLookup: false,
            useNotoSansJpFont: false, showActionButtons: translate, selectionScript: selectionScript,
            showCopyButton: copy, enlargeSmallText: enlarge, textEnlargementAmount: amount,
            smallTextThreshold: threshold, showFurigana: furigana)
    }

    @MainActor func testSavedAndLiveStarsHaveTheSameIconSizeAndCoordinates() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        for copy in [false, true] {
            for x in [36, 212] {
                let sample = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
                    textBoxes: [MokuroTextBox(left: x, top: 160, width: 78, height: 80,
                        fontSize: 16, vertical: false, lines: ["こんにちは。"])])
                var reference: [String]?
                for saved in [false, true] {
                    let html = MangaPageHtml.build(page: sample, backgroundCssColor: "#000", selectionScript: "",
                        scanNonJapaneseText: false, viewportCssWidth: 320, viewportCssHeight: 640,
                        showCopyButton: saved || copy, showTranslationButton: !saved, showFurigana: false,
                        savedBlocks: saved ? ["p0b0"] : [], hideCopyForSavedTranslation: !copy)
                    try await load(html, in: browser)
                    let value = try await browser.web.evaluateJavaScript("""
                    (() => {
                      const box = document.querySelector('.ocr-box');
                      const r = box.getBoundingClientRect();
                      window.hoshiManga.handleTap(r.x+r.width/2, r.y+r.height/2, 16);
                      const star = document.querySelector('.ocr-ai-btn');
                      const copy = document.querySelector('.ocr-copy-btn');
                      const shape = star.querySelector('svg').innerHTML;
                      const frame = el => {
                        if (!el || !el.offsetWidth) return 'hidden';
                        const b = el.getBoundingClientRect();
                        if (document.elementFromPoint(b.x+b.width/2, b.y+b.height/2).closest('button') !== el)
                          throw new Error('Action is not hittable');
                        return [b.x,b.y,b.width,b.height].join(',');
                      };
                      return [shape, frame(star), frame(copy), String(star.offsetWidth)];
                    })()
                    """)
                    let current = try XCTUnwrap(value as? [String])
                    XCTAssertTrue(current[0].contains("M11 2.5l1.8 4.7"))
                    XCTAssertNotEqual(current[1], "hidden")
                    XCTAssertEqual(current[2] != "hidden", copy)
                    XCTAssertEqual(current[3], copy ? "26" : "30")
                    if let reference { XCTAssertEqual(current, reference) } else { reference = current }
                }
            }
        }
    }

    @MainActor func testCopyOnlyPageOmitsTranslateEvenAfterAnEnabledPageWasCached() async {
        var settings = config(copy: true)
        let cache = MangaPageRenderCache()
        let enabled = await cache.htmlFor(page: page, config: settings)
        XCTAssertTrue(enabled.contains(#"<button class="ocr-action-btn ocr-ai-btn""#))
        settings.showTranslationButton = false
        let copyOnly = await cache.htmlFor(page: page, config: settings)
        XCTAssertFalse(copyOnly.contains(#"<button class="ocr-action-btn ocr-ai-btn""#))
        XCTAssertTrue(copyOnly.contains(#"<button class="ocr-action-btn ocr-copy-btn""#))
        XCTAssertFalse(copyOnly.contains(#"<body class="translate-only""#))
    }

    @MainActor func testCopyAndTranslationRemainIndependentlyTappableAfterSettingsChanges() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let cache = MangaPageRenderCache()
        for (translate, copy) in [(true, true), (false, true), (false, false), (true, false), (false, true)] {
            let settings = config(copy: copy, translate: translate, furigana: false)
            try await load(await cache.htmlFor(page: page, config: settings), in: browser)
            let result = try await browser.web.evaluateJavaScript("""
            (() => {
              const manga = window.hoshiManga;
              const tap = element => {
                const r = element.getBoundingClientRect();
                return manga.handleTap(r.x + r.width / 2, r.y + r.height / 2, 16);
              };
              const reveal = () => tap(document.querySelector('.ocr-box'));
              if (reveal() !== '__revealed__') throw new Error('Bubble did not open');
              const row = document.querySelector('.ocr-actions');
              if (!row) return [];
              const buttons = [...row.querySelectorAll('button')].sort((a, b) =>
                a.getBoundingClientRect().left - b.getBoundingClientRect().left);
              if (!buttons.length) throw new Error('Empty toolbar');
              return buttons.map(button => {
                if (!row.classList.contains('is-visible')) reveal();
                if (!button.offsetWidth || !button.offsetHeight) throw new Error('Hidden button');
                return tap(button);
              });
            })()
            """)
            let expected = (copy ? ["__copied__"] : []) + (translate ? ["__ai__"] : [])
            XCTAssertEqual(result as? [String], expected, "Translation \(translate), copy \(copy)")
        }
    }

    @MainActor func testCopyAcceptsEdgeTapsFingerDriftAndKeyboardActivation() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let cache = MangaPageRenderCache()
        // Leave room on the left for both icons and Copy's expanded outer hit area.
        let sample = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: [MokuroTextBox(left: 100, top: 120, width: 48, height: 180,
                                      fontSize: 19, vertical: true, lines: ["こんにちは。"])])
        for translate in [false, true] {
            let settings = config(copy: true, translate: translate, furigana: false)
            try await load(await cache.htmlFor(page: sample, config: settings), in: browser)
            let copied = expectation(description: "Keyboard and touch each copy once")
            copied.expectedFulfillmentCount = 2
            copied.assertForOverFulfill = true
            browser.copyTapped = { text in
                XCTAssertEqual(text, "こんにちは。")
                copied.fulfill()
            }
            browser.translationTapped = { _, _ in XCTFail("Copy must not trigger translation") }
            let result = try await browser.web.evaluateJavaScript("""
            (() => {
              const host = window.hoshiManga;
              const box = document.querySelector('.ocr-box');
              const button = document.querySelector('.ocr-copy-btn');
              const paired = !!document.querySelector('.ocr-ai-btn');
              const reveal = () => {
                const r = box.getBoundingClientRect();
                if (host.handleTap(r.x + r.width/2, r.y + r.height/2, 16) !== '__revealed__')
                  throw new Error('Expected a fresh reveal');
              };
              reveal();
              button.click(); // keyboard and accessibility activation with no pointer location
              reveal();
              const r = button.getBoundingClientRect();
              const x = paired ? r.left - 12 : r.left + 2, y = r.y + r.height/2;
              for (const dy of [-19, 0, 19]) {
                const hit = document.elementFromPoint(r.x + r.width/2, y + dy);
                if (hit?.closest('.ocr-copy-btn') !== button) throw new Error('Short vertical target');
              }
              if (document.elementFromPoint(x, y)?.closest('.ocr-copy-btn') !== button)
                throw new Error('Missed outer edge of Copy');
              function send(type, dx) {
                const e = new Event(type, {bubbles:true, cancelable:true});
                const contacts = [{clientX:x+dx, clientY:y}];
                Object.defineProperties(e, {touches:{value:type === 'touchend' ? [] : contacts},
                    changedTouches:{value:contacts}});
                button.dispatchEvent(e);
              }
              send('touchstart', 0); send('touchmove', 24); send('touchend', 0);
              if (!box.classList.contains('revealed')) throw new Error('Drag activated Copy');
              send('touchstart', 0); send('touchend', 10);
              button.dispatchEvent(new MouseEvent('click', {clientX:x, clientY:y, bubbles:true}));
              return !box.classList.contains('revealed');
            })()
            """)
            XCTAssertEqual(result as? Bool, true)
            await fulfillment(of: [copied], timeout: 5)
        }
    }

    @MainActor func testSmallTextPreferenceDefaultsOnAndPersistsIndependentlyOfCardSettings() {
        let defaults = UserDefaults.standard, key = "mangaEnlargeSmallText"
        let saved = defaults.object(forKey: key)
        let savedCompound = defaults.object(forKey: "mangaTextEnlargement.ios")
        defer {
            ReaderPreferencesStore.shared.reset()
            if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) }
            if let savedCompound { defaults.set(savedCompound, forKey: "mangaTextEnlargement.ios") } else { defaults.removeObject(forKey: "mangaTextEnlargement.ios") }
        }
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: "mangaTextEnlargement.ios")
        ReaderPreferencesStore.shared.reset()
        let preferences = UserConfig()
        XCTAssertTrue(preferences.mangaEnlargeSmallText)
        let dictionary = preferences.dictionaryCard, translation = preferences.translationCard
        preferences.mangaEnlargeSmallText = false
        XCTAssertFalse(UserConfig().mangaEnlargeSmallText)
        XCTAssertEqual(preferences.dictionaryCard, dictionary)
        XCTAssertEqual(preferences.translationCard, translation)
    }

    @MainActor func testCachedPageUsesAndroidImageRelativeSizeAndOriginalSizeWhenEnlargementIsDisabled() async throws {
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let measurement = """
        (() => {
          const box = document.querySelector('.ocr-box');
          const before = parseFloat(getComputedStyle(box).fontSize);
          box.classList.add('revealed');
          return [before, parseFloat(getComputedStyle(box).fontSize)];
        })()
        """
        try await load(await cache.htmlFor(page: page, config: config()), in: browser)
        let bigValue = try await browser.web.evaluateJavaScript(measurement)
        let big = try XCTUnwrap(bigValue as? [Double])
        try await load(await cache.htmlFor(page: page, config: config(enlarge: false)), in: browser)
        let exactValue = try await browser.web.evaluateJavaScript(measurement)
        let exact = try XCTUnwrap(exactValue as? [Double])
        XCTAssertEqual(big[1], big[0], accuracy: 0.01)
        XCTAssertGreaterThan(big[1], exact[1])
        XCTAssertEqual(big[0], 19, accuracy: 0.1)
        XCTAssertEqual(exact[1], exact[0], accuracy: 0.01)
        XCTAssertEqual(exact[0], 8, accuracy: 0.1)
        // Returning to the original preference can reuse its cached page without changing behavior.
        try await load(await cache.htmlFor(page: page, config: config()), in: browser)
        let repeatedValue = try await browser.web.evaluateJavaScript(measurement)
        let repeated = try XCTUnwrap(repeatedValue as? [Double])
        XCTAssertEqual(repeated[1], big[1], accuracy: 0.1)
    }

    func testMokuroSourceGlyphSizesAndBoostMatchAndroidWithoutGeometryDependentScaling() throws {
        let sourceSizes = [8, 18, 30, 45, 0]
        let blocks: [[String: Any]] = sourceSizes.enumerated().map { index, size in
            ["box": [10, 20, 200 + index * 70, 500], "font_size": size,
             "vertical": index % 2 == 0, "lines": [String(repeating: "学校", count: index + 1)],
             "lines_coords": [[[0, 0], [100, 0], [100, 100], [0, 100]]]]
        }
        let data = try JSONSerialization.data(withJSONObject: ["pages": [[
            "img_path": "fixture.png", "img_width": 1400, "img_height": 2100, "blocks": blocks
        ]]])
        let book = try XCTUnwrap(JSONDecoder().decode(RawMokuro.self, from: data).toMokuroBook(fallbackTitle: "Fixture"))
        let boxes = try XCTUnwrap(book.pages.first).textBoxes
        XCTAssertEqual(boxes.map(\.fontSize), [19, 24, 30, 45, 15])
        XCTAssertEqual(boxes.map(\.originalFontSize), [8, 18, 30, 45, 1])
        XCTAssertEqual(boxes.map { $0.revealFontSize(enlargeSmallText: false) }, [8, 18, 30, 45, 1])
        XCTAssertEqual(boxes.map { $0.revealFontSize(enlargeSmallText: true) }, [19, 24, 30, 45, 15])
        let encoded = try JSONEncoder().encode(boxes[0])
        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        older.removeValue(forKey: "originalFontSize")
        let oldBox = try JSONDecoder().decode(MokuroTextBox.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertEqual(oldBox.originalFontSize, oldBox.fontSize)
    }

    func testRepeatedGlyphSizesAcrossPagesKeepTheirSourceBlockIndexes() throws {
        let data = Data("""
            {"pages":[
              {"img_path":"first.jpg","blocks":[
                {"box":[0,0,20,20],"font_size":8.9},
                {"box":[0,0,20,20],"font_size":18},
                {"box":[0,0,20,20],"font_size":30}
              ]},
              {"img_path":"second.jpg","blocks":[
                {"box":[0,0],"font_size":12},
                {"box":[0,0,20,20],"font_size":30},
                {"box":[0,0,20,20],"font_size":8},
                {"box":[0,0,20,20],"font_size":18}
              ]}
            ]}
            """.utf8)
        let book = try XCTUnwrap(JSONDecoder().decode(RawMokuro.self, from: data).toMokuroBook(fallbackTitle: "Fixture"))
        XCTAssertEqual(book.pages[0].textBoxes.map(\.fontSize), [19, 24, 30])
        XCTAssertEqual(book.pages[1].textBoxes.map(\.fontSize), [30, 19, 24])
        XCTAssertEqual(book.pages[1].textBoxes.map(\.originalFontSize), [30, 8, 18])
        XCTAssertEqual(book.pages[1].textBoxes.map(\.blockIndex), [1, 2, 3])
    }

    func testEveryEnlargementSettingPreservesSourceSizeOrder() {
        let configuration = MangaTextEnlargement.configuration
        let originals = Array(1...120)
        for threshold in configuration.threshold.min...configuration.threshold.max {
            for amount in configuration.amount.min...configuration.amount.max {
                let settings = MangaTextEnlargement(amount: amount, threshold: threshold)
                let output = settings.fontSizes(originals: originals)
                XCTAssertEqual(output.count, originals.count)
                guard zip(output, output.dropFirst()).allSatisfy({ $0 <= $1 }) else {
                    return XCTFail("Size order changed at amount \(amount), cutoff \(threshold)")
                }
                for (original, result) in zip(originals, output) {
                    if original < threshold && !(original...threshold).contains(result) ||
                        original >= threshold && result != original {
                        return XCTFail("Invalid size \(result) for source \(original), amount \(amount), cutoff \(threshold)")
                    }
                }
            }
        }
    }

    func testPresetAndSliderValuesKeepTheAndroidBaseline() {
        let configuration = MangaTextEnlargement.configuration
        XCTAssertEqual(configuration.amount.sliderRange, 0...100)
        XCTAssertEqual(configuration.amount.step, 5)
        XCTAssertEqual(configuration.threshold.sliderRange, 10...60)
        XCTAssertEqual(configuration.threshold.step, 1)
        XCTAssertEqual(configuration.presets.map(\.id), ["subtle", "balanced", "strong"])
        XCTAssertEqual(configuration.presets.map(\.amount), [25, 50, 75])
        XCTAssertEqual(configuration.presets.map(\.threshold), [24, 30, 40])
        let originals = [12, 20, 30, 40, 12]
        XCTAssertEqual(configuration.presets.map {
            MangaTextEnlargement(amount: $0.amount, threshold: $0.threshold).fontSizes(originals: originals)
        }, [[15, 21, 30, 40, 15], [21, 25, 30, 40, 21], [33, 35, 37, 40, 33]])
    }

    func testCorruptedStoredSizesClampToAndroidLimitsAndPreserveBatchOrder() {
        let originals = [Int.min, -10, 0, 1, 6, 50, Int.max]
        XCTAssertEqual(MangaTextEnlargement(amount: .max, threshold: .min).fontSizes(originals: originals),
                       [10, 10, 10, 10, 10, 50, .max])
        XCTAssertEqual(MangaTextEnlargement(enabled: false, amount: .max, threshold: .max).fontSizes(originals: originals),
                       [1, 1, 1, 1, 6, 50, .max])
        XCTAssertTrue(MangaTextEnlargement().fontSizes(originals: []).isEmpty)
    }

    @MainActor func testPagePreviewRevealsEveryBubbleWithoutLookupAndKeepsOriginalComparison() async throws {
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        var preview = config(amount: 75, threshold: 40)
        preview.textSizePreview = true
        try await load(await cache.htmlFor(page: page, config: preview), in: browser)
        let result = try await browser.web.evaluateJavaScript("""
            (() => { const boxes = [...document.querySelectorAll('.ocr-box')];
              return [boxes.every(b => b.classList.contains('revealed')), parseFloat(getComputedStyle(boxes[0]).fontSize)]; })()
            """)
        let values = try XCTUnwrap(result as? [NSNumber])
        XCTAssertTrue(values[0].boolValue)
        XCTAssertEqual(values[1].doubleValue, 32, accuracy: 0.1)
        preview.enlargeSmallText = false
        try await load(await cache.htmlFor(page: page, config: preview), in: browser)
        let original = try await browser.web.evaluateJavaScript("parseFloat(getComputedStyle(document.querySelector('.ocr-box')).fontSize)")
        XCTAssertEqual(try XCTUnwrap(original as? Double), 8, accuracy: 0.1)
    }

    @MainActor func testPreviewAndReaderUseIdenticalPageAndGlyphGeometryIncludingSpreads() async throws {
        let cache = MangaPageRenderCache()
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: [MokuroTextBox(left: 250, top: 3, width: 65, height: 185,
                fontSize: 21, vertical: true, lines: ["学校で本を読む。"], originalFontSize: 12),
                MokuroTextBox(left: 30, top: 250, width: 190, height: 70,
                    fontSize: 40, vertical: false, lines: ["大きな文字"], blockIndex: 1, originalFontSize: 40)])
        let facingPage = MokuroPage(index: 1, imagePath: "facing.png", imageWidth: 400, imageHeight: 600,
            textBoxes: page.textBoxes)
        let measurement = """
            (() => {
              const rect = e => { const r = e.getBoundingClientRect(); return [r.x,r.y,r.width,r.height]; };
              const boxes = [...document.querySelectorAll('.ocr-box')];
              if (!boxes.every(box => box.classList.contains('revealed'))) return 'unrevealed boxes';
              if (!boxes[0].querySelector('rt') || boxes[0].dataset.furiganaFitted !== '1') return 'unfitted ruby';
              return [innerWidth,innerHeight,
                ...[...document.querySelectorAll('.frame')].flatMap(rect),
                ...boxes.flatMap(e => [parseFloat(getComputedStyle(e).fontSize),...rect(e),...rect(e.querySelector('p'))])];
            })()
            """
        for viewport in [CGSize(width: 744, height: 1133), CGSize(width: 1133, height: 744)] {
            let browser = try MangaTestBrowser(viewport: viewport)
            defer { browser.close() }
            let left: MokuroPage? = viewport.width > viewport.height ? facingPage : nil
            let readerConfig = config(amount: 75, threshold: 40, viewport: viewport)
            try await load(await cache.htmlFor(page: page, leftPage: left, config: readerConfig), in: browser)
            _ = try await browser.web.evaluateJavaScript("""
                document.querySelectorAll('.ocr-box').forEach(box => {
                  window.hoshiManga.prepareReveal(box);
                  box.classList.add('revealed');
                  window.hoshiManga.tryWrapFallback(box);
                  window.hoshiManga.fitFurigana(box);
                });
                """)
            let normalValue = try await browser.web.evaluateJavaScript(measurement)
            let normal = try XCTUnwrap(normalValue as? [Double])
            var preview = readerConfig
            preview.textSizePreview = true
            try await load(await cache.htmlFor(page: page, leftPage: left, config: preview), in: browser)
            let actualValue = try await browser.web.evaluateJavaScript(measurement)
            let actual = try XCTUnwrap(actualValue as? [Double])
            XCTAssertEqual(actual, normal, "Preview must use the reader's exact image and OCR geometry")
        }
    }

    @MainActor func testPageKeysReturnAfterDismissingPageNumberWithoutNavigation() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }

        let controller = MangaWebViewController()
        var turns: [NavigationDirection] = []
        @MainActor func page(enabled: Bool, takesKeyboard: Bool = true) -> MangaReaderWebView {
            MangaReaderWebView(controller: controller, backgroundColor: .black, onNavigate: { turns.append($0) },
                onTextSelected: { _, _ in }, onTapOutside: {}, onAskAi: { _, _, _ in }, onCopy: { _, _ in },
                onPageReady: { _ in }, pageTurnEnabled: enabled, takesKeyboard: takesKeyboard)
        }
        @MainActor func reader(_ view: UIView) -> MangaKeyCommandWebView? {
            if let page = view as? MangaKeyCommandWebView { return page }
            return view.subviews.lazy.compactMap { reader($0) }.first
        }
        @MainActor func ownsFocus(_ view: UIView) -> Bool {
            view.isFirstResponder || view.subviews.contains { ownsFocus($0) }
        }
        let token = controller.load(html: "<html><head></head><body>3–4</body></html>", allowedImagePaths: [])
        let host = UIHostingController(rootView: page(enabled: true))
        let presenter = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        host.modalPresentationStyle = .overFullScreen
        presenter.present(host, animated: false)
        for _ in 0..<250 where !controller.isCurrentPageReady { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(controller.isCurrentPageReady)
        let web = try XCTUnwrap(reader(host.view))
        for _ in 0..<50 where !ownsFocus(web) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(ownsFocus(web))
        let right = try XCTUnwrap(web.keyCommands?.first { $0.input == UIKeyCommand.inputRightArrow })
        let left = try XCTUnwrap(web.keyCommands?.first { $0.input == UIKeyCommand.inputLeftArrow })
        let field = UITextField(frame: CGRect(x: 30, y: 100, width: 160, height: 44))
        field.text = "3"

        // Cancel and submitting the current page both leave the displayed document untouched.
        for command in [right, left] {
            host.rootView = page(enabled: false, takesKeyboard: false)
            host.view.layoutIfNeeded()
            XCTAssertNil(web.keyCommands)
            window.addSubview(field)
            XCTAssertTrue(field.becomeFirstResponder())
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertTrue(field.isFirstResponder)
            XCTAssertNil(web.keyCommands)
            let count = turns.count
            let action = try XCTUnwrap(command.action)
            _ = web.perform(action, with: command)
            XCTAssertEqual(turns.count, count)
            host.rootView = page(enabled: true)
            host.view.layoutIfNeeded()
            field.removeFromSuperview()
            for _ in 0..<50 where !ownsFocus(web) { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(ownsFocus(web), "The same web view must take arrow keys when the field closes")
            XCTAssertTrue(UIApplication.shared.sendAction(action, to: nil, from: command, for: nil))
            XCTAssertEqual(controller.loadToken, token)
            XCTAssertTrue(reader(host.view) === web)
        }
        XCTAssertEqual(turns, [.backward, .forward])

        // A different editor, a child presentation or a hidden page must not lose focus to the reader.
        host.rootView = page(enabled: false)
        host.view.layoutIfNeeded()
        window.addSubview(field)
        XCTAssertTrue(field.becomeFirstResponder())
        host.rootView = page(enabled: true)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertNil(web.keyCommands)
        field.removeFromSuperview()
        let modal = UIViewController()
        modal.modalPresentationStyle = .overFullScreen
        host.present(modal, animated: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(host.presentedViewController === modal)
        XCTAssertNil(web.keyCommands)
        host.dismiss(animated: false)
        for _ in 0..<50 where host.presentedViewController != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(web.keyCommands)
        web.isHidden = true
        XCTAssertNil(web.keyCommands)
        _ = web.perform(try XCTUnwrap(right.action), with: right)
        XCTAssertEqual(turns.count, 2)
    }

    @MainActor func testPreviewAndReaderRestoreZoomAndPanAfterReloadAndRecovery() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let controller = MangaWebViewController()
        let imageRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: imageRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: imageRoot) }
        let pixel = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try pixel.write(to: imageRoot.appendingPathComponent(page.imagePath))
        controller.bookRootForScheme = imageRoot
        var ready: XCTestExpectation?
        window.rootViewController = UIHostingController(rootView:
            MangaReaderWebView(controller: controller, backgroundColor: .black,
                onNavigate: { _ in }, onTextSelected: { _, _ in }, onTapOutside: {},
                onAskAi: { _, _, _ in }, onCopy: { _, _ in }, onPageReady: { _ in ready?.fulfill() },
                pageTurnEnabled: false)
                .ignoresSafeArea())
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        let cache = MangaPageRenderCache()
        let normalConfig = config(viewport: window.bounds.size)
        var previewConfig = normalConfig
        previewConfig.textSizePreview = true
        let normal = await cache.htmlFor(page: page, config: normalConfig)
        let preview = await cache.htmlFor(page: page, config: previewConfig)
        let zoomed = MangaViewportState(zoomScale: 1.7, offsetX: 95, offsetY: 175)
        let previewReady = expectation(description: "Retried preview reaches ready")
        ready = previewReady
        let superseded = controller.load(html: preview, allowedImagePaths: [page.imagePath],
            preservingViewport: zoomed, textSizePreview: true)
        controller.reissueCurrentPage()
        XCTAssertGreaterThan(controller.loadToken, superseded)
        await fulfillment(of: [previewReady], timeout: 10)
        XCTAssertTrue(controller.isCurrentPageReady)
        let actual = try XCTUnwrap(controller.viewportForReload())
        XCTAssertEqual(actual.zoomScale, zoomed.zoomScale, accuracy: 0.01)
        XCTAssertEqual(actual.offsetX, zoomed.offsetX, accuracy: 1)
        XCTAssertEqual(actual.offsetY, zoomed.offsetY, accuracy: 1)

        let readerReady = expectation(description: "Updated reader page reaches ready")
        ready = readerReady
        controller.load(html: normal, allowedImagePaths: [page.imagePath], preservingViewport: actual)
        await fulfillment(of: [readerReady], timeout: 10)
        XCTAssertTrue(controller.isCurrentPageReady)
        let updated = try XCTUnwrap(controller.viewportForReload())
        XCTAssertEqual(updated.zoomScale, zoomed.zoomScale, accuracy: 0.01)
        XCTAssertEqual(updated.offsetX, zoomed.offsetX, accuracy: 1)
        XCTAssertEqual(updated.offsetY, zoomed.offsetY, accuracy: 1)

        let fittedReady = expectation(description: "A fresh reader page still starts fitted")
        ready = fittedReady
        controller.load(html: normal, allowedImagePaths: [page.imagePath])
        await fulfillment(of: [fittedReady], timeout: 10)
        let fitted = try XCTUnwrap(controller.viewportForReload())
        XCTAssertEqual(fitted.zoomScale, 1, accuracy: 0.01)
        XCTAssertEqual(fitted.offsetX, 0, accuracy: 1)
        XCTAssertEqual(fitted.offsetY, 0, accuracy: 1)
    }

    func testAdjustableEnlargementUsesTheSameCurveAsThePreview() {
        XCTAssertEqual([12, 20, 30, 40].map { MangaTextEnlargement().fontSize(original: $0) }, [21, 25, 30, 40])
        XCTAssertEqual([12, 20, 30, 40].map { MangaTextEnlargement(amount: 75, threshold: 40).fontSize(original: $0) }, [33, 35, 37, 40])
        XCTAssertEqual(MangaTextEnlargement(enabled: false, amount: 100, threshold: 60).fontSize(original: 8), 8)
        XCTAssertEqual(MangaTextEnlargement(amount: 0, threshold: 60).fontSize(original: 8), 8)
        XCTAssertEqual(MangaTextEnlargement(amount: 100, threshold: 40).fontSize(original: 8), 40)
        XCTAssertEqual(MangaTextEnlargement(amount: 100, threshold: 40).fontSize(original: 45), 45)
        XCTAssertEqual(MangaTextEnlargement(amount: 58, threshold: 51).fontSize(original: 1), 30)
    }

    @MainActor func testRenderCacheUsesAmountAndThresholdWithoutReimportingManga() async throws {
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        for (amount, threshold, expected) in [(50, 30, 19), (100, 40, 40), (0, 40, 8), (50, 30, 19)] {
            try await load(await cache.htmlFor(page: page, config: config(amount: amount, threshold: threshold)), in: browser)
            let value = try await browser.web.evaluateJavaScript("""
                (() => { const box = document.querySelector('.ocr-box');
                  box.classList.add('revealed'); window.hoshiManga.tryWrapFallback(box);
                  return parseFloat(getComputedStyle(box).fontSize); })()
                """)
            XCTAssertEqual(try XCTUnwrap(value as? Double), Double(expected), accuracy: 0.1)
        }
    }

    func testUnusedLineCoordinatesDoNotAffectParsedBook() throws {
        let block: [String: Any] = [
            "box": [10, 20, 110, 420], "font_size": 18.125,
            "vertical": true, "lines": ["学校で本を読む。"]
        ]
        func parse(coordinates: Any?) throws -> MokuroBook {
            var source = block
            source["lines_coords"] = coordinates
            let data = try JSONSerialization.data(withJSONObject: ["pages": [[
                "img_path": "fixture.png", "img_width": 1400,
                "img_height": 2100, "blocks": [source]
            ]]])
            return try XCTUnwrap(JSONDecoder().decode(RawMokuro.self, from: data)
                .toMokuroBook(fallbackTitle: "Fixture"))
        }
        let expected = try parse(coordinates: nil)
        XCTAssertEqual(try parse(coordinates: NSNull()), expected)
        XCTAssertEqual(try parse(coordinates: "malformed coordinates"), expected)
        let quadrilateral = [[10.125, 20.75], [110.125, 20.75], [110.125, 420.75], [10.125, 420.75]]
        XCTAssertEqual(try parse(coordinates: Array(repeating: quadrilateral, count: 4_096)), expected)
        XCTAssertEqual(expected.pages[0].textBoxes[0].fontSize, 24)
        XCTAssertEqual(expected.pages[0].textBoxes[0].originalFontSize, 18)
    }

    @MainActor func testIPadOCRLookupKeepsImageRelativeFontAndTranslationButtonStableWithRuby() async throws {
        let text = "学校で本を読む。"
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 1400, imageHeight: 2100,
            textBoxes: [MokuroTextBox(left: 450, top: 700, width: 110, height: 500,
                fontSize: 19, vertical: true, lines: [text], blockIndex: 3, originalFontSize: 8)])
        let cache = MangaPageRenderCache()
        for viewport in [CGSize(width: 744, height: 1133), CGSize(width: 1133, height: 744)] {
            let browser = try MangaTestBrowser(viewport: viewport)
            defer { browser.close() }
            for enlarge in [true, false] {
                for copy in [true, false] {
                    try await load(await cache.htmlFor(page: page,
                        config: config(enlarge: enlarge, copy: copy, viewport: viewport)), in: browser)
                    let value = try await browser.web.evaluateJavaScript("""
                    (() => {
                      const box = document.querySelector('.ocr-box'), manga = window.hoshiManga;
                      let lookups = 0;
                      window.hoshiSelection = {clearSelection() {}, selectText() {lookups++; return '学校';}};
                      const fontBefore = parseFloat(getComputedStyle(box).fontSize);
                      function tapBox() { const r = box.getBoundingClientRect(); return manga.handleTap(r.left+r.width/2, r.top+r.height/2, 16); }
                      function snapshot() {
                        const actions = document.querySelector('.ocr-actions');
                        const r = actions.querySelector('.ocr-ai-btn').getBoundingClientRect();
                        return {x:r.x,y:r.y,width:r.width,height:r.height,placement:actions.dataset.placement,
                          font:parseFloat(getComputedStyle(box).fontSize), visible:actions.classList.contains('is-visible')};
                      }
                      const firstResult = tapBox(), first = snapshot();
                      const lookupResult = tapBox(), second = snapshot();
                      const thirdResult = tapBox(), third = snapshot();
                      const actions = document.querySelector('.ocr-actions');
                      return {fontBefore,firstResult,lookupResult,thirdResult,first,second,third,lookups,
                        hasRuby:box.querySelectorAll('rt').length > 0,source:manga.bubbleText(box),
                        actionText:actions.dataset.bubbleText,block:actions.dataset.blockId};
                    })()
                    """)
                    let fields = try XCTUnwrap(value as? [String: Any])
                    XCTAssertEqual(fields["firstResult"] as? String, "__revealed__")
                    XCTAssertEqual(fields["lookupResult"] as? String, "学校")
                    XCTAssertEqual(fields["thirdResult"] as? String, "学校")
                    XCTAssertEqual(fields["lookups"] as? Int, 2)
                    XCTAssertEqual(fields["hasRuby"] as? Bool, true)
                    XCTAssertEqual(fields["source"] as? String, text)
                    XCTAssertEqual(fields["actionText"] as? String, text)
                    XCTAssertEqual(fields["block"] as? String, "p0b3")
                    let expectedFont = Double(enlarge ? 19 : 8) * min(Double(viewport.width) / 1400, Double(viewport.height) / 2100)
                    XCTAssertEqual(try XCTUnwrap(fields["fontBefore"] as? Double), expectedFont, accuracy: 0.03)
                    let first = try XCTUnwrap(fields["first"] as? [String: Any])
                    XCTAssertEqual(first["visible"] as? Bool, true)
                    XCTAssertEqual(try XCTUnwrap(first["font"] as? Double), expectedFont, accuracy: 0.03)
                    XCTAssertGreaterThan(try XCTUnwrap(first["width"] as? Double), 25)
                    for key in ["second", "third"] {
                        let repeated = try XCTUnwrap(fields[key] as? [String: Any])
                        XCTAssertEqual(repeated["visible"] as? Bool, true)
                        XCTAssertEqual(repeated["placement"] as? String, first["placement"] as? String)
                        for metric in ["x", "y", "width", "height", "font"] {
                            XCTAssertEqual(try XCTUnwrap(repeated[metric] as? Double), try XCTUnwrap(first[metric] as? Double), accuracy: 0.01)
                        }
                    }
                }
            }
        }
    }

    @MainActor func testHorizontalRubyWrapRestoresOriginalFontAndReopensWithStableActions() async throws {
        let viewport = CGSize(width: 744, height: 1133)
        let text = String(repeating: "学校で本を読みます。", count: 2)
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 744, imageHeight: 1133,
            textBoxes: [MokuroTextBox(left: 300, top: 100, width: 80, height: 800,
                fontSize: 19, vertical: false, lines: [text], blockIndex: 5, originalFontSize: 8)])
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        let cache = MangaPageRenderCache()
        try await load(await cache.htmlFor(page: page, config: config(viewport: viewport)), in: browser)
        let value = try await browser.web.evaluateJavaScript("""
        (() => {
          const box = document.querySelector('.ocr-box'), manga = window.hoshiManga;
          let lookups = 0;
          window.hoshiSelection = {clearSelection() {}, selectText() {lookups++; return '学校';}};
          const originalStyle = box.style.cssText, originalFont = box.style.fontSize;
          const fontBefore = parseFloat(getComputedStyle(box).fontSize);
          function tapBox() {
            const r = box.getBoundingClientRect();
            return manga.handleTap(r.left+r.width/2, r.top+r.height/2, 16);
          }
          function snapshot() {
            const actions = document.querySelector('.ocr-actions');
            const r = actions.querySelector('.ocr-ai-btn').getBoundingClientRect();
            return {x:r.x,y:r.y,width:r.width,height:r.height,placement:actions.dataset.placement,
              visible:actions.classList.contains('is-visible'),font:parseFloat(getComputedStyle(box).fontSize),
              wrap:box.classList.contains('wrap'),source:manga.bubbleText(box),
              actionText:actions.dataset.bubbleText,block:actions.dataset.blockId};
          }
          const revealResult = tapBox(), first = snapshot();
          const lookupResult = tapBox(), second = snapshot();
          manga.clearRevealed();
          const reset = {style:box.style.cssText,font:box.style.fontSize,
            computedFont:parseFloat(getComputedStyle(box).fontSize),wrap:box.classList.contains('wrap'),
            visible:document.querySelector('.ocr-actions').classList.contains('is-visible'),
            hasOriginalFont:'wrapOriginalFontSize' in box.dataset};
          const reopenResult = tapBox(), reopened = snapshot();
          const reopenedLookupResult = tapBox(), reopenedLookup = snapshot();
          return {fontBefore,originalFont,originalStyle,revealResult,lookupResult,reopenResult,
            reopenedLookupResult,lookups,hasRuby:box.querySelectorAll('rt').length > 0,
            first,second,reset,reopened,reopenedLookup};
        })()
        """)
        let fields = try XCTUnwrap(value as? [String: Any])
        XCTAssertEqual(fields["hasRuby"] as? Bool, true)
        XCTAssertEqual(fields["revealResult"] as? String, "__revealed__")
        XCTAssertEqual(fields["reopenResult"] as? String, "__revealed__")
        XCTAssertEqual(fields["lookupResult"] as? String, "学校")
        XCTAssertEqual(fields["reopenedLookupResult"] as? String, "学校")
        XCTAssertEqual(fields["lookups"] as? Int, 2)
        let first = try XCTUnwrap(fields["first"] as? [String: Any])
        let originalFont = try XCTUnwrap(fields["originalFont"] as? String)
        XCTAssertTrue(originalFont.hasSuffix("cqw"))
        XCTAssertEqual(first["wrap"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(first["font"] as? Double),
            try XCTUnwrap(fields["fontBefore"] as? Double), accuracy: 0.01)
        let reset = try XCTUnwrap(fields["reset"] as? [String: Any])
        XCTAssertEqual(reset["font"] as? String, originalFont)
        XCTAssertEqual(reset["style"] as? String, fields["originalStyle"] as? String)
        XCTAssertEqual(try XCTUnwrap(reset["computedFont"] as? Double),
            try XCTUnwrap(fields["fontBefore"] as? Double), accuracy: 0.01)
        XCTAssertEqual(reset["wrap"] as? Bool, false)
        XCTAssertEqual(reset["visible"] as? Bool, false)
        XCTAssertEqual(reset["hasOriginalFont"] as? Bool, false)
        for key in ["first", "second", "reopened", "reopenedLookup"] {
            let snapshot = try XCTUnwrap(fields[key] as? [String: Any])
            XCTAssertEqual(snapshot["visible"] as? Bool, true)
            XCTAssertEqual(snapshot["wrap"] as? Bool, true)
            XCTAssertEqual(snapshot["source"] as? String, text)
            XCTAssertEqual(snapshot["actionText"] as? String, text)
            XCTAssertEqual(snapshot["block"] as? String, "p0b5")
            XCTAssertEqual(snapshot["placement"] as? String, first["placement"] as? String)
            for metric in ["x", "y", "width", "height", "font"] {
                XCTAssertEqual(try XCTUnwrap(snapshot[metric] as? Double),
                    try XCTUnwrap(first[metric] as? Double), accuracy: 0.01)
            }
        }
    }

    @MainActor func testMangaLookupUsesRoomierSideAndActionsUseTheOtherSide() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let cache = MangaPageRenderCache()
        let probe = """
        (() => {
          const manga = window.hoshiManga;
          const box = document.querySelector('.ocr-box');
          const row = document.querySelector('.ocr-actions');
          const hit = (x,y) => document.elementFromPoint(x,y)?.closest('.ocr-action-btn');
          const same = (a,b) => ['x','y','width','height'].every(key => a[key] === b[key]);
          box.style.cssText = 'left:85px;top:200px;width:48px;height:200px;font-size:14px';
          box.querySelector('p').textContent = '猫';
          box.classList.add('revealed');
          const snapshots = [];
          for (const vertical of [false, true]) {
            box.classList.toggle('vertical', vertical);
            for (const left of [85, 197]) {
              box.style.left = left + 'px';
              manga.placeActions(box);
              // The dictionary's lookup rect includes an invisible margin around the bubble.
              const bubble = manga.renderedBoxRect(box);
              const dictionaryOnRight = manga.lookupOpensOnRight(manga.lookupBubbleRect(box));
              const home = row.getBoundingClientRect();
              const gap = dictionaryOnRight ? bubble.left - home.right : home.left - bubble.right;
              const y = home.top + home.height/2;
              const star = row.querySelector('.ocr-ai-btn'), copy = row.querySelector('.ocr-copy-btn');
              const outer = dictionaryOnRight && copy ? copy : star;
              const bounds = outer.getBoundingClientRect();
              const buttonsTappable = [star, copy].filter(Boolean).every(button => {
                const r = button.getBoundingClientRect();
                return [-21, 0, 21].every(dy => hit(r.x+r.width/2, y+dy) === button);
              });
              manga.placeActions(box);
              snapshots.push({
                visible: row.classList.contains('is-visible'),
                aligned: Math.abs(home.top - bubble.top) < 1 && Math.abs(gap - 3) < 1,
                copyFirst: !copy || Math.abs(star.getBoundingClientRect().left - copy.getBoundingClientRect().right - 3) < 0.5,
                textClear: !hit(dictionaryOnRight ? bubble.left + 1 : bubble.right - 1, y),
                outerTappable: hit(dictionaryOnRight ? bounds.right - 40 : bounds.left + 40, y) === outer,
                correctSide: dictionaryOnRight === (left === 85),
                steady: same(home, row.getBoundingClientRect()),
                buttonsTappable
              });
            }
          }
          return snapshots;
        })()
        """
        for copy in [false, true] {
            try await load(await cache.htmlFor(page: page, config: config(copy: copy, furigana: false)), in: browser)
            let result = try await browser.web.evaluateJavaScript(probe)
            let checks = try XCTUnwrap(result as? [[String: Bool]])
            XCTAssertEqual(checks.count, 4)
            for (index, snapshot) in checks.enumerated() {
                XCTAssertEqual(snapshot.count, 8)
                for (name, passed) in snapshot { XCTAssertTrue(passed, "\(name), copy \(copy), layout \(index)") }
            }
        }
    }

    @MainActor func testTallZoomedColumnFitsBothControlsInRemainingSpace() async throws {
        let viewport = CGSize(width: 390, height: 840)
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        let sample = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 390, imageHeight: 840,
            textBoxes: [MokuroTextBox(left: 4, top: 3, width: 80, height: 250,
                fontSize: 16, vertical: true, lines: ["日本語"])])
        try await load(await MangaPageRenderCache().htmlFor(page: sample,
            config: config(enlarge: false, copy: true, furigana: false, viewport: viewport)), in: browser)
        let result = try await browser.web.evaluateJavaScript("""
        (() => {
          const manga = window.hoshiManga, box = document.querySelector('.ocr-box');
          const row = document.querySelector('.ocr-actions'), scale = 3;
          manga.setHostViewport(scale, 0, 0, 0);
          // At 250px the largest opening is below. At 265px only the inside edge fits.
          return [250, 265].flatMap(height => [true, false].map(leftEdge => {
            manga.clearRevealed();
            box.style.cssText = `box-sizing:border-box;left:${leftEdge ? 4 : 46}px;top:3px;width:80px;height:${height}px;font-size:16px`;
            manga.prepareReveal(box);
            box.classList.add('revealed');
            manga.placeActions(box);
            const r = row.getBoundingClientRect(), text = manga.renderedBoxRect(box);
            const gap = height === 250 ? r.top - text.bottom :
              (leftEdge ? r.left - text.right : text.left - r.right);
            const buttons = [...row.querySelectorAll('button')];
            return r.left >= 3.9 && r.right <= 126.1 && r.bottom <= 276.1 && Math.abs(gap - 3) < 0.1 &&
              buttons.length === 2 && buttons.every(button => {
                const rect = button.getBoundingClientRect();
                return Math.min(rect.width, rect.height) * scale >= 44 &&
                  document.elementFromPoint(rect.x + rect.width/2, rect.y + rect.height/2)?.closest('button') === button;
              });
          }));
        })()
        """)
        XCTAssertEqual(result as? [Bool], [true, true, true, true])
    }

    @MainActor func testTallEdgeColumnsKeepSavedTranslationAndCopyReachableAtFitAndZoom() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 744, height: 1133))
        defer { browser.close() }
        let script = try String(contentsOf: XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js")),
                                encoding: .utf8)
        let sample = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 744, imageHeight: 1133,
            textBoxes: [MokuroTextBox(left: 4, top: 4, width: 28, height: 1125, fontSize: 20, vertical: true,
                                     lines: [String(repeating: "あ", count: 55)])])
        for copy in [false, true] {
            let html = MangaPageHtml.build(page: sample, backgroundCssColor: "#000", selectionScript: script,
                scanNonJapaneseText: false, viewportCssWidth: 744, viewportCssHeight: 1133,
                showCopyButton: true, showTranslationButton: false, showFurigana: false,
                savedBlocks: ["p0b0"], hideCopyForSavedTranslation: !copy)
            try await load(html, in: browser)
            let value = try await browser.web.evaluateJavaScript("""
            (() => {
              const manga = window.hoshiManga, box = document.querySelector('.ocr-box');
              const row = document.querySelector('.ocr-actions');
              const results = [];
              for (const scale of [1, 2]) for (const leftEdge of [true, false]) {
                manga.setHostViewport(scale, 0, 0, 44);
                const x = (leftEdge ? 4 : 712) / scale;
                box.style.cssText = `left:${x}px;top:${4/scale}px;width:${28/scale}px;height:${1125/scale}px;font-size:${20/scale}px`;
                const tap = () => manga.handleTap(x + 14/scale, 315/scale, 16);
                if (tap() !== '__revealed__') throw new Error('Reveal failed');
                const first = row.getBoundingClientRect();
                if (!first.width) throw new Error('Missing actions on a tall column');
                if (!tap()) throw new Error('Lookup failed');
                const bubble = window.hoshiSelection.lastMangaBubbleRect;
                const bounds = row.getBoundingClientRect();
                const rect = box.getBoundingClientRect();
                const buttons = [...row.querySelectorAll('button')].filter(b => b.offsetWidth);
                const tappable = buttons.every(button => {
                  const r = button.getBoundingClientRect();
                  return document.elementFromPoint(r.x+r.width/2, r.y+r.height/2)?.closest('button') === button;
                });
                results.push({
                  stable: first.x === bounds.x && first.y === bounds.y,
                  clear: leftEdge ? bounds.left >= rect.right : bounds.right <= rect.left,
                  reserved: leftEdge ? bubble.x + bubble.width >= bounds.right * scale : bubble.x <= bounds.left * scale,
                  side: window.hoshiSelection.lastMangaLookupOnRight === leftEdge,
                  tappable: tappable && buttons.length === \(copy ? 2 : 1)
                });
                manga.clearRevealed();
              }
              return results;
            })()
            """)
            let results = try XCTUnwrap(value as? [[String: Bool]])
            XCTAssertEqual(results.count, 4)
            for result in results {
                for (name, passed) in result { XCTAssertTrue(passed, name) }
            }
        }
    }

    @MainActor func testSoloTranslateHasThirtyPercentMoreAreaAndKeepsClearOfRevealedText() async throws {
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let measurement = """
        (() => {
          const box = document.querySelector('.ocr-box');
          box.classList.add('revealed');
          window.hoshiManga.tryWrapFallback(box);
          window.hoshiManga.placeActions(box);
          const action = document.querySelector('.ocr-ai-btn').getBoundingClientRect();
          const copy = document.querySelector('.ocr-copy-btn');
          const text = window.hoshiManga.renderedTextRects(box);
          const overlap = text.some(r => Math.min(r.right, action.right) > Math.max(r.left, action.left) &&
                                        Math.min(r.bottom, action.bottom) > Math.max(r.top, action.top));
          return { width: action.width, height: action.height, copyHidden: copy === null, overlap };
        })()
        """
        try await load(await cache.htmlFor(page: page, config: config(copy: true)), in: browser)
        let pairValue = try await browser.web.evaluateJavaScript(measurement)
        let pair = try XCTUnwrap(pairValue as? [String: Any])
        try await load(await cache.htmlFor(page: page, config: config()), in: browser)
        let oneValue = try await browser.web.evaluateJavaScript(measurement)
        let one = try XCTUnwrap(oneValue as? [String: Any])
        let pairedArea = try XCTUnwrap(pair["width"] as? Double) * XCTUnwrap(pair["height"] as? Double)
        let soloArea = try XCTUnwrap(one["width"] as? Double) * XCTUnwrap(one["height"] as? Double)
        XCTAssertEqual(soloArea / pairedArea, 1.14 * 1.14, accuracy: 0.015)
        XCTAssertEqual(pair["copyHidden"] as? Bool, false)
        XCTAssertEqual(one["copyHidden"] as? Bool, true)
        XCTAssertEqual(one["overlap"] as? Bool, false)
    }

    @MainActor func testMangaReadingPreferencesPersistWithSafeDefaults() {
        let defaults = UserDefaults.standard
        let keys = ["mangaShowFurigana", "disablePageTurnAnimation", "mangaHideCopyForSavedTranslation"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            ReaderPreferencesStore.shared.reset()
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        keys.forEach { defaults.removeObject(forKey: $0) }
        ReaderPreferencesStore.shared.reset()
        let settings = UserConfig()
        XCTAssertTrue(settings.mangaShowFurigana)
        XCTAssertTrue(settings.mangaHideCopyForSavedTranslation)
        settings.mangaHideCopyForSavedTranslation = false
        XCTAssertFalse(UserConfig().mangaHideCopyForSavedTranslation)
        XCTAssertFalse(settings.disablePageTurnAnimation)
        settings.mangaShowFurigana = false
        settings.disablePageTurnAnimation = true
        XCTAssertFalse(UserConfig().mangaShowFurigana)
        XCTAssertTrue(UserConfig().disablePageTurnAnimation)
    }

    @MainActor func testWelcomeMangaAppliesReadingsOnlyToRegisteredOriginalBubbles() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let key = "seiun.welcomeManga.installation"
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            UserDefaults.standard.set(saved, forKey: key)
            try? FileManager.default.removeItem(at: temp)
        }
        let manga = try XCTUnwrap(NSDataAsset(name: "SeiunWelcome")?.data)
        let glossary = try XCTUnwrap(NSDataAsset(name: "SeiunWelcomeGlossary")?.data)
        let dictionaries = temp.appendingPathComponent("Dictionaries/Term")
        let books = temp.appendingPathComponent("Books")
        // An identical file imported first cannot take the place of the tutorial.
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        let source = temp.appendingPathComponent("Imported.cbz")
        try manga.write(to: source)
        let copy = try await MokuroImportWorker.shared.importBundle(from: source, booksDirectory: books)
        let book = try await TutorialManga.install(manga: manga, glossary: glossary, books: books,
                                                   dictionaries: dictionaries, registerTutorial: true)
        let root = books.appendingPathComponent(try XCTUnwrap(book.folder))
        XCTAssertTrue(WelcomeManga.matches(id: book.id, root: root))
        XCTAssertFalse(WelcomeManga.matches(id: UUID(), root: root))
        XCTAssertEqual(WelcomeManga.registeredID, book.id)

        let replay = try await TutorialManga.install(manga: manga, glossary: glossary, books: books,
                                                     dictionaries: dictionaries, registerTutorial: true)
        XCTAssertEqual(replay.id, book.id)
        XCTAssertNotEqual(replay.id, copy.id)
        let copyRoot = books.appendingPathComponent(try XCTUnwrap(copy.folder))
        XCTAssertFalse(WelcomeManga.matches(id: copy.id, root: copyRoot))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: books.path).count, 2)

        let pages = try MokuroBookParser.shared.parse(bookRoot: root).pages
        guard pages.count == 3 else { return XCTFail("Expected three tutorial pages") }
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        XCTAssertEqual(pages.map(\.textBoxes.count), [3, 4, 1])
        var settings = config(copy: true, furigana: false)
        settings.welcomeManga = true
        settings.showTranslationButton = false
        // Compare actual revealed type, including inherited defaults, on the same page.
        let revealedStyle = """
        (() => {
          const box = document.querySelector('[data-hoshi-block="p1b0"]');
          box.classList.add('revealed');
          const style = getComputedStyle(box.querySelector('p'));
          const type = [style.fontFamily, style.fontWeight, style.color];
          box.classList.remove('revealed');
          return type;
        })()
        """
        var tutorialType: [String]?
        for page in pages {
            let html = await cache.htmlFor(page: page, config: settings)
            XCTAssertFalse(html.contains("tutorial-heading"))
            XCTAssertFalse(html.contains("tutorial-tip"))
            XCTAssertFalse(html.contains(#"<button class="ocr-action-btn ocr-ai-btn""#))
            let picture = try Data(contentsOf: root.appendingPathComponent(page.imagePath))
            let actualPage = html.replacingOccurrences(of: "src=\"\(page.imagePath)\"",
                with: "src=\"data:image/jpeg;base64,\(picture.base64EncodedString())\"")
            try await load(actualPage, in: browser)
            let visible = try await browser.web.callAsyncJavaScript("""
            await document.images[0].decode();
            await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
            return document.images[0].naturalWidth === 2880 && document.images[0].naturalHeight === 4160;
            """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(visible as? Bool, true)
            let shot = XCTAttachment(image: try await browser.web.takeSnapshot(configuration: nil))
            shot.name = "Seiun Welcome page \(page.index + 1)"
            shot.lifetime = .keepAlways
            add(shot)
            if page.index == 1 {
                tutorialType = try await browser.web.evaluateJavaScript(revealedStyle) as? [String]
            }
            try await checkWelcomePlacement(in: browser)
            let hiddenExamples = try await browser.web.evaluateJavaScript("""
            (() => {
              const layer = document.querySelector('.ocr-layer');
              const hidden = () => getComputedStyle(layer, '::before').content !== 'none';
              const blocks = [];
              for (const box of layer.querySelectorAll('.ocr-box[data-hoshi-block]')) {
                if (hidden()) return ['stuck'];
                box.classList.add('revealed');
                if (hidden()) return ['hidden before lookup'];
                const mark = document.createElement('span');
                mark.className = 'manga-word-highlight';
                box.querySelector('p').append(mark);
                if (hidden()) blocks.push(box.dataset.hoshiBlock);
                mark.remove();
                if (hidden()) return ['stuck after lookup'];
                box.classList.remove('revealed');
              }
              return blocks;
            })()
            """) as? [String]
            XCTAssertEqual(hiddenExamples, [["p0b2"], ["p1b0"], []][page.index])
            let result = try await browser.web.evaluateJavaScript("""
            (() => {
              const manga = window.hoshiManga, ruby = [], lesson = [];
              for (const box of document.querySelectorAll('.ocr-box[data-hoshi-block]')) {
                manga.clearRevealed();
                manga.prepareReveal(box);
                box.classList.add('revealed');
                manga.placeActions(box);
                if (box.querySelector('ruby rt')) ruby.push(box.dataset.hoshiBlock);
                if (document.querySelector('.ocr-lesson-btn')?.offsetWidth) lesson.push(box.dataset.hoshiBlock);
              }
              return { ruby, lesson };
            })()
            """) as? [String: [String]]
            XCTAssertEqual(result?["ruby"], page.index == 1 ? ["p1b1"] : [])
            XCTAssertEqual(result?["lesson"], page.index == 1 ? ["p1b3"] : [])
        }

        // The same cached source must inherit the reader’s choices on an ordinary import.
        settings.welcomeManga = false
        try await load(await cache.htmlFor(page: pages[1], config: settings), in: browser)
        let readerType = try await browser.web.evaluateJavaScript(revealedStyle) as? [String]
        XCTAssertEqual(try XCTUnwrap(tutorialType), try XCTUnwrap(readerType))
        let plain = try await browser.web.evaluateJavaScript("document.querySelectorAll('ruby, .ocr-lesson-btn').length")
        XCTAssertEqual(plain as? Int, 0)
        settings.showFurigana = true
        try await load(await cache.htmlFor(page: pages[1], config: settings), in: browser)
        let inherited = try await browser.web.evaluateJavaScript("""
        document.querySelector('[data-hoshi-block="p1b0"] ruby rt') !== null
        """)
        XCTAssertEqual(inherited as? Bool, true)

        for viewport in [CGSize(width: 393, height: 852), CGSize(width: 744, height: 1133)] {
            let reader = try MangaTestBrowser(viewport: viewport)
            defer { reader.close() }
            settings = config(copy: true, furigana: true, viewport: viewport)
            settings.welcomeManga = true
            for page in pages {
                try await load(await cache.htmlFor(page: page, config: settings), in: reader)
                try await checkWelcomePlacement(in: reader)
                let readings = try await reader.web.evaluateJavaScript("""
                Array.from(document.querySelectorAll('.ocr-box[data-hoshi-block]'))
                  .filter(box => box.querySelector('ruby rt')).map(box => box.dataset.hoshiBlock)
                """) as? [String]
                XCTAssertEqual(readings, page.index == 1 ? ["p1b1"] : [])
            }
        }

        try Data("changed".utf8).write(to: root.appendingPathComponent("images/page-1.jpg"))
        XCTAssertFalse(WelcomeManga.matches(id: book.id, root: root))
    }

    /// Compare actual WebKit glyph centers with the printed, centered Japanese columns.
    /// A change in line-height, padding, ruby or vertical alignment must not move tap targets.
    @MainActor private func checkWelcomePlacement(in browser: MangaTestBrowser) async throws {
        let result = try await browser.web.evaluateJavaScript("""
        (() => {
          const manga = window.hoshiManga, offsets = {};
          for (const box of document.querySelectorAll('.ocr-box[data-hoshi-block]')) {
            manga.clearRevealed();
            const original = box.getBoundingClientRect(), id = box.dataset.hoshiBlock;
            const em = parseFloat(getComputedStyle(box).fontSize), ruby = id === 'p1b1';
            manga.prepareReveal(box);
            box.classList.add('revealed');
            manga.fitFurigana(box);
            manga.placeActions(box);
            const lines = box.dataset.ocrText.split('\\n');
            const walker = document.createTreeWalker(box.querySelector('p'), NodeFilter.SHOW_TEXT);
            let col = 0, row = 0, maxError = 0;
            for (let node = walker.nextNode(); node; node = walker.nextNode()) {
              if (node.parentElement.closest('rt')) continue;
              for (let i = 0; i < node.length; ++i) {
                if (node.data[i] === '\\n') { ++col; row = 0; continue; }
                const span = document.createRange();
                span.setStart(node, i); span.setEnd(node, i + 1);
                const r = span.getBoundingClientRect();
                const x = original.left + original.width / 2 +
                  (((lines.length - 1)/2 - col) * (ruby ? 1.7 : 1.35) - (ruby ? 0.175 : 0)) * em;
                const y = original.top + original.height/2 + (row + .5 - lines[col].length/2) * em;
                maxError = Math.max(maxError, Math.abs(r.left + r.width/2 - x)/em,
                                    Math.abs(r.top + r.height/2 - y)/em);
                ++row;
              }
            }
            if (col !== lines.length - 1 || row !== lines[col].length) throw new Error("Missing text in " + id);
            offsets[id] = maxError;
          }
          manga.clearRevealed();
          return offsets;
        })()
        """)
        let offsets = try XCTUnwrap(result as? [String: Double])
        XCTAssertFalse(offsets.isEmpty)
        for (block, error) in offsets {
            XCTAssertLessThan(error, 0.20, "Revealing \(block) moved a character by \(error) em")
        }
    }

    @MainActor func testWelcomeLessonDoesNotInterceptCopyEdge() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 500, height: 640))
        defer { browser.close() }
        let sample = MokuroPage(index: 1, imagePath: "fixture.png", imageWidth: 500, imageHeight: 640,
            textBoxes: [MokuroTextBox(left: 120, top: 120, width: 110, height: 220,
                fontSize: 16, vertical: true, lines: WelcomeManga.lesson.bubbleText.components(separatedBy: "\n"),
                blockIndex: 3)])
        let html = MangaPageHtml.build(page: sample, backgroundCssColor: "#000", selectionScript: "",
            scanNonJapaneseText: false, viewportCssWidth: 500, viewportCssHeight: 640,
            showCopyButton: true, showTranslationButton: false, welcomeManga: true)
        try await load(html, in: browser)
        let result = try await browser.web.evaluateJavaScript("""
        (() => {
          const manga = window.hoshiManga, box = document.querySelector('.ocr-box');
          manga.prepareReveal(box);
          box.classList.add('revealed');
          manga.placeActions(box);
          const row = document.querySelector('.ocr-actions');
          if (row.dataset.placement !== 'left' || !row.querySelector('.ocr-lesson-btn').offsetWidth)
            throw new Error('Expected paired Copy and EN to the left');
          const r = row.querySelector('.ocr-copy-btn').getBoundingClientRect();
          return manga.handleTap(r.right - 2, r.top + r.height/2, 16);
        })()
        """)
        XCTAssertEqual(result as? String, "__copied__")
    }

    @MainActor func testWelcomeMangaLessonWorksInSpreadWithToolbarOffAndNoLiveRequest() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let lesson = WelcomeManga.lesson
        let second = MokuroPage(index: 1, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: [MokuroTextBox(left: 55, top: 320, width: 190, height: 170,
                fontSize: 18, vertical: true, lines: lesson.bubbleText.components(separatedBy: "\n"), blockIndex: 3)])
        let html = MangaPageHtml.build(page: page, leftPage: second, backgroundCssColor: "#000",
            selectionScript: "", scanNonJapaneseText: false, viewportCssWidth: 320, viewportCssHeight: 640,
            showActionButtons: false, showTranslationButton: true, welcomeManga: true)
        XCTAssertFalse(html.contains(#"<button class="ocr-action-btn ocr-ai-btn""#))
        XCTAssertFalse(html.contains(#"<button class="ocr-action-btn ocr-copy-btn""#))
        let tapped = expectation(description: "Local lesson button sent the original text and block")
        browser.translationTapped = { text, block in
            XCTAssertEqual(text, lesson.bubbleText)
            XCTAssertEqual(block, "p1b3")
            tapped.fulfill()
        }
        try await load(html, in: browser)
        let closed = try await browser.web.evaluateJavaScript("""
        (() => {
          const box = document.querySelector('[data-hoshi-block="p1b3"]'), manga = window.hoshiManga;
          manga.prepareReveal(box);
          box.classList.add('revealed');
          manga.placeActions(box);
          const button = document.querySelector('button[aria-label="Show translation"]');
          const r = button.getBoundingClientRect();
          if (!r.width || !r.height) return false;
          manga.handleTap(r.x + r.width / 2, r.y + r.height / 2, 16);
          return !button.offsetWidth && !box.classList.contains('revealed');
        })()
        """)
        XCTAssertEqual(closed as? Bool, true)
        await fulfillment(of: [tapped], timeout: 5)
    }

    @MainActor func testGeneratedRubyPreservesCanonicalOCRAndCachedPreferenceChanges() async throws {
        let text = "😀学校に行きます。\n本を読む。"
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: [MokuroTextBox(left: 60, top: 120, width: 160, height: 100,
                fontSize: 16, vertical: false, lines: text.components(separatedBy: "\n"))])
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let probe = """
        (() => {
          const box = document.querySelector('.ocr-box'), manga = window.hoshiManga;
          manga.prepareReveal(box); box.classList.add('revealed'); manga.fitFurigana(box); manga.placeActions(box);
          const clone = box.querySelector('p').cloneNode(true);
          clone.querySelectorAll('rt, rp').forEach(node => node.remove());
          return { source:manga.bubbleText(box), base:clone.textContent,
            action:document.querySelector('.ocr-actions').dataset.bubbleText,
            readings:Array.from(box.querySelectorAll('rt')).map(rt => rt.textContent),
            bases:Array.from(box.querySelectorAll('ruby span')).map(base => base.textContent) };
        })()
        """
        for enabled in [true, false, true] {
            try await load(await cache.htmlFor(page: page, config: config(enlarge: false, copy: true, furigana: enabled)), in: browser)
            let result = try await browser.web.evaluateJavaScript(probe)
            let fields = try XCTUnwrap(result as? [String: Any])
            XCTAssertEqual(fields["source"] as? String, text)
            XCTAssertEqual(fields["base"] as? String, text)
            XCTAssertEqual(fields["action"] as? String, text)
            let readings = try XCTUnwrap(fields["readings"] as? [String])
            XCTAssertEqual(readings.contains("がっこう"), enabled)
            XCTAssertEqual((fields["bases"] as? [String])?.contains("学校"), enabled)
            if !enabled { XCTAssertTrue(readings.isEmpty) }
        }
    }

    @MainActor func testCompactVerticalRubyPreservesColumnAndTapGeometry() async throws {
        let viewport = CGSize(width: 500, height: 500)
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        let lines = ["学校だ", "働いて", "志を", "旅行と", "新聞を"]
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 500, imageHeight: 500,
            textBoxes: [MokuroTextBox(left: 150, top: 100, width: 150, height: 90,
                fontSize: 24, vertical: true, lines: lines)])
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let settings = config(enlarge: false, viewport: viewport, selectionScript: try String(contentsOf: url, encoding: .utf8))
        try await load(await MangaPageRenderCache().htmlFor(page: page, config: settings), in: browser)
        let result = try await browser.web.evaluateJavaScript("""
        (() => {
          const box = document.querySelector('.ocr-box'), manga = window.hoshiManga;
          const p = box.querySelector('p');
          const em = parseFloat(getComputedStyle(box).fontSize);
          // Exercise known short and long readings independently of the system dictionary version.
          const words = [['学校','がっこう'], ['働','はたら'], ['志','こころざし'], ['旅行','りょこう'], ['新聞','しんぶん']];
          box.dataset.readings = JSON.stringify(words.map(([text, reading]) => ({
            start: box.dataset.ocrText.indexOf(text), length: text.length, reading
          })));
          manga.applyFurigana();
          const runs = [...box.querySelectorAll('ruby')];
          manga.prepareReveal(box);
          box.classList.add('revealed');
          manga.fitFurigana(box);
          const plate = box.getBoundingClientRect();
          const cells = runs.map(run => run.querySelector('span').getBoundingClientRect());
          const readings = runs.map(run => run.querySelector('rt').getBoundingClientRect());
          const pitches = cells.slice(1).map((cell,i) => (cells[i].left - cell.left) / em);
          const work = readings[1]; // Three kana on 働.
          const readingSize = i => parseFloat(getComputedStyle(runs[i].querySelector('rt')).fontSize) / em;
          manga.handleTap(work.left + work.width / 2, work.top + work.height / 2, 16);
          window.hoshiSelection.highlightSelection(1);
          const marks = [...(CSS.highlights.get('hoshi-selection') ?? [])];
          const mark = p.querySelector('.manga-word-highlight span')?.getBoundingClientRect();
          const result = {
            source: manga.bubbleText(box), width: plate.width / em, pitches,
            readingSize: readingSize(0), longReadingSize: readingSize(2),
            fits: readings.every((r,i) => r.right <= plate.right + 0.5 &&
              r.left >= cells[i].right - 0.12 * em && r.bottom <= plate.bottom + 0.5),
            compact: work.top >= cells[1].top - 0.5 && work.bottom <= cells[1].bottom + 0.5,
            selected: marks.map(range => range.toString()).join(''),
            aligned: !!mark && ['top','left','bottom','right'].every(edge => Math.abs(mark[edge] - cells[1][edge]) < 1)
          };
          // The right edge of 校 overlaps its own reading. The left edge of 旅
          // overlaps the next column's reading before the bubble expands.
          window.hoshiSelection.clearSelection();
          result.right = manga.handleTap(cells[0].right - 0.06 * em, cells[0].top + 1.5 * em, 16);
          manga.clearRevealed();
          manga.setSingleTapLookup(true);
          const trip = runs[3].querySelector('span').getBoundingClientRect();
          result.left = manga.handleTap(trip.left + 0.06 * em, trip.top + 0.5 * em, 16);
          return result;
        })()
        """)
        let values = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(values["source"] as? String, lines.joined(separator: "\n"))
        XCTAssertLessThan(try XCTUnwrap(values["width"] as? Double), 7.4)
        let pitches = try XCTUnwrap(values["pitches"] as? [Double])
        XCTAssertEqual(pitches.count, lines.count - 1)
        for pitch in pitches { XCTAssertEqual(pitch, 1.37, accuracy: 0.04) }
        XCTAssertEqual(try XCTUnwrap(values["readingSize"] as? Double), 0.4, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(values["longReadingSize"] as? Double), 0.34, accuracy: 0.01)
        XCTAssertEqual(values["fits"] as? Bool, true)
        XCTAssertEqual(values["compact"] as? Bool, true)
        XCTAssertEqual(values["selected"] as? String, "働")
        XCTAssertEqual(values["aligned"] as? Bool, true)
        XCTAssertTrue((values["right"] as? String)?.hasPrefix("校") == true)
        XCTAssertTrue((values["left"] as? String)?.hasPrefix("旅行") == true)
    }

    @MainActor func testTallSavedBubbleFitsIdenticallyOnFirstAndSubsequentReveals() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: [MokuroTextBox(left: 200, top: 5, width: 36, height: 630, fontSize: 20,
                                      vertical: true, lines: [String(repeating: "学校に行く。", count: 8)], blockIndex: 0)])
        for copy in [false, true] {
            let html = MangaPageHtml.build(page: page, backgroundCssColor: "#000", selectionScript: "",
                scanNonJapaneseText: false, viewportCssWidth: 320, viewportCssHeight: 640,
                showCopyButton: copy, showTranslationButton: false, enlargeSmallText: false,
                showFurigana: true, savedBlocks: ["p0b0"], hideCopyForSavedTranslation: true)
            try await load(html, in: browser)
            let result = try await browser.web.evaluateJavaScript("""
            (() => {
              const manga = window.hoshiManga, box = document.querySelector('.ocr-box');
              if (!box.querySelector('rt')) throw new Error('Missing readings');
              function reveal() {
                if (manga.handleTap(218, 200, 16) !== '__revealed__') throw new Error('Reveal failed');
                const r = box.getBoundingClientRect();
                const star = document.querySelector('.ocr-ai-btn').getBoundingClientRect();
                if (!star.height || document.querySelector('.ocr-copy-btn')?.offsetWidth)
                  throw new Error('Expected only the saved star');
                return [r.width, r.height, star.x, star.y];
              }
              const first = reveal();
              manga.clearRevealed();
              return [first, reveal()];
            })()
            """)
            let opens = try XCTUnwrap(result as? [[Double]])
            XCTAssertEqual(opens.count, 2)
            XCTAssertEqual(opens.first, opens.last, "Stale toolbar measurements changed the plate or star, copy \(copy)")
        }
    }

    @MainActor func testLongRubyBubbleScrollsWithoutShrinkingAndReopensAtBeginning() async throws {
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: [MokuroTextBox(left: 280, top: 600, width: 30, height: 30,
                fontSize: 24, vertical: true, lines: [String(repeating: "学校に行く。", count: 180)])])
        let cache = MangaPageRenderCache()
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        try await load(await cache.htmlFor(page: page, config: config(enlarge: false)), in: browser)
        let result = try await browser.web.evaluateJavaScript("""
        (() => {
          const box = document.querySelector('.ocr-box'), p = box.querySelector('p'), manga = window.hoshiManga;
          const originalRect = box.getBoundingClientRect(), font = parseFloat(getComputedStyle(box).fontSize);
          manga.prepareReveal(box); box.classList.add('revealed'); manga.fitFurigana(box);
          const scrolling = box.classList.contains('furigana-scroll');
          const rect = box.getBoundingClientRect(), fittedFont = parseFloat(getComputedStyle(box).fontSize);
          p.scrollLeft = -100; p.scrollTop = 100;
          manga.clearRevealed();
          const reset = box.getBoundingClientRect();
          const restored = ['left','top','width','height'].every(key => Math.abs(reset[key] - originalRect[key]) < 0.01);
          manga.prepareReveal(box); box.classList.add('revealed'); manga.fitFurigana(box);
          return {scrolling, restored, font, fittedFont, left:rect.left, top:rect.top,
            right:rect.right, bottom:rect.bottom, scrollLeft:p.scrollLeft, scrollTop:p.scrollTop};
        })()
        """)
        let fields = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(fields["scrolling"] as? Bool, true)
        XCTAssertEqual(fields["restored"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(fields["font"] as? Double), try XCTUnwrap(fields["fittedFont"] as? Double), accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(fields["left"] as? Double), 0)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(fields["top"] as? Double), 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(fields["right"] as? Double), 320)
        XCTAssertLessThanOrEqual(try XCTUnwrap(fields["bottom"] as? Double), 640)
        XCTAssertEqual(fields["scrollLeft"] as? Double, 0)
        XCTAssertEqual(fields["scrollTop"] as? Double, 0)
    }

    @MainActor func testVerticalDotRunsFitOneCellAndKeepThreeVisibleDots() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let text = "と．．．ところで\n・友・・・本"
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: [true, false].map { vertical in
                MokuroTextBox(left: 32, top: vertical ? 40 : 450, width: vertical ? 180 : 270,
                              height: vertical ? 380 : 120, fontSize: vertical ? 40 : 20,
                              vertical: vertical, lines: text.components(separatedBy: "\n"))
            })
        try await load(MangaPageHtml.build(page: page, backgroundCssColor: "#fff", selectionScript: "",
            scanNonJapaneseText: false, viewportCssWidth: 320, viewportCssHeight: 640,
            enlargeSmallText: false, showFurigana: true), in: browser)
        let ready = try await browser.web.callAsyncJavaScript("""
            const box = document.querySelector('.ocr-box.vertical'), p = box.querySelector('p');
            const copy = p.cloneNode(true);
            copy.querySelectorAll('rt').forEach(r => r.remove());
            window.hoshiManga.prepareReveal(box);
            box.classList.add('revealed');
            return copy.textContent === text && window.hoshiManga.bubbleText(box) === text &&
                !document.querySelector('.ocr-box:not(.vertical) .ocr-dots') &&
                [...p.querySelectorAll('.ocr-dots')].map(d => d.textContent).join('|') === '．．．|・・・';
        """, arguments: ["text": text], contentWorld: .page)
        XCTAssertEqual(ready as? Bool, true)
        for (index, size) in [(0, 18.8), (0, 40.0), (1, 18.8), (1, 40.0)] {
            var bounds = [CGRect](), ink = [Double]()
            for original in [true, false] {
                let rect = try await browser.web.callAsyncJavaScript("""
                    const dots = document.querySelectorAll('.ocr-dots')[index];
                    dots.closest('p').style.fontSize = size + 'px';
                    dots.style.all = original ? 'unset' : '';
                    await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
                    const r = dots.getBoundingClientRect();
                    return [r.x, r.y, r.width, r.height];
                """, arguments: ["index": index, "size": size, "original": original], contentWorld: .page)
                let r = try XCTUnwrap(rect as? [Double])
                let options = WKSnapshotConfiguration()
                options.rect = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
                bounds.append(options.rect)
                let shot = try await browser.web.takeSnapshot(configuration: options)
                let image = try XCTUnwrap(shot.cgImage)
                let gray = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue))
                gray.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                let pixels = try XCTUnwrap(gray.data).assumingMemoryBound(to: UInt8.self)
                ink.append((0..<(image.width * image.height)).reduce(0.0) { $0 + Double(255 - pixels[$1]) })
                if !original {
                    // Measure the painted dots independently of WebKit's reported glyph bounds.
                    // Each third of a single cell needs one distinct dark mark, with white gaps.
                    var bands = [Int]()
                    var dark = false
                    for y in 0..<image.height {
                        let row = pixels.advanced(by: y * image.width)
                        let now = (0..<image.width).contains { row[$0] < 185 }
                        if now && !dark { bands.append(y) }
                        dark = now
                    }
                    XCTAssertEqual(bands.count, 3, "Dot rows \(bands) at size \(size)")
                    for (i, start) in bands.enumerated() {
                        XCTAssertEqual(Double(start) / Double(image.height), (Double(i) + 0.5) / 3,
                                       accuracy: 0.14)
                    }
                }
            }
            XCTAssertEqual(bounds[0].height, size * 3, accuracy: 1)
            XCTAssertEqual(bounds[1].height, size, accuracy: 1, "Three dots must take one character cell")
            XCTAssertGreaterThan(ink[1], ink[0] * 0.15, "Dots should remain visible")
            XCTAssertLessThan(ink[1], ink[0] * 0.85, "Repeated dots should look smaller")
        }
    }

    @MainActor func testVerticalEllipsisVariantsKeepLookupOnPrintedCells() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let variants = ["．．．", "・・・", "...", "･･･", "·．・", "・・", "・・・・", ".....", "．．．．．．", "・", "…", "……"]
        let cells =    [1,       1,       1,     1,    1,       1,      2,        2,       2,          1,   1,   2]
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 640,
            textBoxes: variants.map {
                MokuroTextBox(left: 60, top: 45, width: 120, height: 500, fontSize: 32,
                              vertical: true, lines: ["と" + $0 + "ところで", "これからどこへ？"])
            })
        try await load(MangaPageHtml.build(page: page, backgroundCssColor: "#fff",
            selectionScript: try String(contentsOf: url, encoding: .utf8), scanNonJapaneseText: false,
            viewportCssWidth: 320, viewportCssHeight: 640, enlargeSmallText: false, showFurigana: false),
            in: browser)
        let errors = try await browser.web.callAsyncJavaScript("""
            const manga = window.hoshiManga, selection = window.hoshiSelection, errors = [];
            const boxes = document.querySelectorAll('.ocr-box.vertical[data-hoshi-block]');
            if (boxes.length !== variants.length) return ['Missing fixtures'];
            boxes.forEach((box, index) => {
                const run = variants[index], p = box.querySelector('p');
                if (run.length <= 1 || run.includes('…')) {
                    if (p.querySelector('.ocr-dots')) errors.push('Changed single or native ellipsis ' + run);
                }
                for (const revealed of [false, true]) {
                    box.classList.toggle('revealed', revealed);
                    const em = parseFloat(getComputedStyle(p).fontSize), origin = p.getBoundingClientRect();
                    for (let i = 0; i < 4; i++) {
                        const hit = selection.getCharacterInContainerAtPoint(box,
                            origin.right - em/2, origin.top + (1.5 + cells[index] + i) * em);
                        const source = hit && selection.mangaContextAt(selection.createWalker(p), hit, box);
                        if (source?.offset !== 1 + run.length + i || source.text !== manga.bubbleText(box)) {
                            errors.push([run, revealed, i, source?.offset].join(':'));
                        }
                    }
                }
                manga.clearRevealed();
            });
            return errors;
        """, arguments: ["variants": variants, "cells": cells], contentWorld: .page)
        XCTAssertEqual(errors as? [String], [])
    }

    @MainActor func testVerticalHighlightCoversTheLastGlyphAndBlendsWrappedColumnsOnce() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 640))
        defer { browser.close() }
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 800, imageHeight: 1600,
            textBoxes: [MokuroTextBox(left: 180, top: 250, width: 250, height: 420,
                fontSize: 47, vertical: true, lines: ["ク．．．患者の", "まだ治まって", "なかったよ"])])
        let html = MangaPageHtml.build(page: page, backgroundCssColor: "#fff",
            selectionScript: try String(contentsOf: url, encoding: .utf8), scanNonJapaneseText: false,
            viewportCssWidth: 320, viewportCssHeight: 640, enlargeSmallText: false, showFurigana: false)
        try await load(html, in: browser)

        // WebKit's range metrics after Japanese punctuation can differ from the
        // actual printed cells. Do not use another Range as the expected position.
        for font in ["Hiragino Mincho ProN", "Hiragino Sans"] {
            let result = try await browser.web.callAsyncJavaScript("""
                const manga = window.hoshiManga, selection = window.hoshiSelection;
                manga.clearRevealed();
                const box = document.querySelector('.ocr-box'), p = box.querySelector('p');
                p.lang = 'ja'; p.style.fontFamily = font;
                manga.prepareReveal(box); box.classList.add('revealed');
                const em = parseFloat(getComputedStyle(p).fontSize), origin = p.getBoundingClientRect();
                const lines = () => manga.renderedTextRects(box).map(r => [r.x, r.y, r.width, r.height]);
                const before = JSON.stringify(lines());
                const hit = selection.getCharacterInContainerAtPoint(box, origin.right - em/2, origin.top + 3.9*em);
                if (!hit || hit.node.textContent[hit.offset] !== '者') return false;
                const source = selection.mangaContextAt(selection.createWalker(p), hit, box);
                if (source?.offset !== 5 || source.text !== box.dataset.ocrText) return false;
                manga.selectBaseHit(hit, 16);
                if (!selection.highlightSelection(2, undefined, '患')) return false;
                const marks = p.querySelectorAll('.manga-word-highlight span');
                if (marks.length !== 1) return false;
                const first = marks[0].getBoundingClientRect(), last = marks[marks.length-1].getBoundingClientRect();
                return JSON.stringify(lines()) === before &&
                       Math.abs(first.top - origin.top - 2*em) <= 1 &&
                       Math.abs(last.bottom - origin.top - 4*em) <= 1;
            """, arguments: ["font": font], contentWorld: .page)
            XCTAssertEqual(result as? Bool, true, font)
        }

        let matched = try await browser.web.callAsyncJavaScript("""
            const manga = window.hoshiManga;
            manga.clearRevealed();
            const box = document.querySelector('.ocr-box'), p = box.querySelector('p');
            p.style.lineHeight = '1'; // force the font's adjacent line boxes to overlap
            manga.prepareReveal(box); box.classList.add('revealed');
            const walker = window.hoshiSelection.createWalker(p);
            let node;
            while ((node = walker.nextNode()) && !node.textContent.includes('治')) {}
            if (!node) return '';
            manga.selectBaseHit({node, offset:node.textContent.indexOf('治')}, 16);
            if (!window.hoshiSelection.highlightSelection(8)) return '';
            const marks = p.querySelectorAll('.manga-word-highlight span');
            if (marks.length !== 2) return '';
            await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
            return [...CSS.highlights.get('hoshi-selection')].map(range => range.toString()).join('');
        """, contentWorld: .page)
        XCTAssertEqual(matched as? String, "治まってなかった")

        // A yellow (#ffd400) strip drawn twice with multiply becomes #ffb000.
        let options = WKSnapshotConfiguration()
        options.rect = CGRect(x: 70, y: 98, width: 110, height: 170)
        let snapshot = try await browser.web.takeSnapshot(configuration: options)
        let image = try XCTUnwrap(snapshot.cgImage)
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var yellow = 0, doubled = 0
        for i in stride(from: 0, to: image.width * image.height * 4, by: 4) {
            guard pixels[i] >= 250, pixels[i + 2] < 5 else { continue }
            if (207...217).contains(pixels[i + 1]) { yellow += 1 }
            if (171...181).contains(pixels[i + 1]) { doubled += 1 }
        }
        XCTAssertGreaterThan(yellow, 100)
        XCTAssertEqual(doubled, 0)
    }

    @MainActor func testVerticalHighlightLeavesSpaceForAdjacentFurigana() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 320, height: 360))
        defer { browser.close() }
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 320, imageHeight: 360,
            textBoxes: [MokuroTextBox(left: 80, top: 30, width: 150, height: 280, fontSize: 24,
                                      vertical: true, lines: ["ヨルさんには悪い", "こうなってもう", "見つからんだろう"])])
        let html = MangaPageHtml.build(page: page, backgroundCssColor: "#fff",
            selectionScript: try String(contentsOf: url, encoding: .utf8), scanNonJapaneseText: false,
            viewportCssWidth: 320, viewportCssHeight: 360, enlargeSmallText: false, showFurigana: false)
        try await load(html, in: browser)
        let separated = try await browser.web.callAsyncJavaScript("""
            const manga = window.hoshiManga, box = document.querySelector('.ocr-box');
            const p = box.querySelector('p');
            box.dataset.readings = JSON.stringify([{start: box.dataset.ocrText.indexOf('見'), length: 1, reading: 'み'}]);
            manga.applyFurigana();
            manga.prepareReveal(box);
            box.classList.add('revealed');
            manga.fitFurigana(box);
            const node = p.firstChild;
            manga.selectBaseHit({node, offset: node.textContent.indexOf('こう')}, 16);
            if (!window.hoshiSelection.highlightSelection(2)) return false;
            if ([...CSS.highlights.get('hoshi-selection')].join('') !== 'こう') return false;
            const mark = p.querySelector('.manga-word-highlight span');
            const r = mark.getBoundingClientRect(), kana = p.querySelector('rt').getBoundingClientRect();
            // Enable hit testing only in this test. WebKit hit tests the clipped paint
            // while getBoundingClientRect still describes the full selection.
            mark.style.pointerEvents = 'auto';
            const y = kana.top + kana.height / 2;
            const painted = (x, y) => document.elementFromPoint(x, y) === mark;
            const mid = r.left + r.width / 2;
            return !painted(Math.max(kana.right, r.left + 1), y) &&
                   painted(mid, r.top + r.height / 4) && painted(mid, r.bottom - r.height / 4);
        """, contentWorld: .page)
        XCTAssertEqual(separated as? Bool, true, "Keep both characters of こう highlighted and leave み clear")
    }

    @MainActor func testMangaWordHighlightBridgesRubyAndKanaInBothDirections() async throws {
        let browser = try MangaTestBrowser(viewport: CGSize(width: 500, height: 500))
        defer { browser.close() }
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 500, imageHeight: 500,
            textBoxes: [false, true].map { vertical in
                MokuroTextBox(left: vertical ? 340 : 40, top: 40, width: vertical ? 100 : 270,
                              height: vertical ? 270 : 100, fontSize: 24, vertical: vertical, lines: ["働いてる。"])
            })
        let html = MangaPageHtml.build(page: page, backgroundCssColor: "#fff",
            selectionScript: try String(contentsOf: url, encoding: .utf8), scanNonJapaneseText: false,
            viewportCssWidth: 500, viewportCssHeight: 500, enlargeSmallText: false, showFurigana: false)
        try await load(html, in: browser)
        let result = try await browser.web.evaluateJavaScript("""
        (() => [...document.querySelectorAll('.ocr-box')].map(box => {
            const manga = window.hoshiManga, p = box.querySelector('p');
            manga.clearRevealed();
            manga.prepareReveal(box);
            box.classList.add('revealed', 'has-furigana');
            p.innerHTML = '<ruby><span>働</span><rt>はたら</rt></ruby><span>いて</span><span>る。</span>';
            const base = p.querySelector('ruby span'), suffix = p.children[1], next = p.children[2];
            const before = next.getBoundingClientRect();
            manga.selectBaseHit({node: base.firstChild, offset: 0}, 16);
            if (!window.hoshiSelection.highlightSelection(3)) return false;
            const marks = p.querySelectorAll('.manga-word-highlight span');
            if (marks.length !== 1) return false;
            const a = base.getBoundingClientRect(), b = suffix.getBoundingClientRect();
            const mark = marks[0].getBoundingClientRect(), after = next.getBoundingClientRect();
            return Math.abs(mark.left - Math.min(a.left, b.left)) < 1 &&
                   Math.abs(mark.right - Math.max(a.right, b.right)) < 1 &&
                   Math.abs(mark.top - Math.min(a.top, b.top)) < 1 &&
                   Math.abs(mark.bottom - Math.max(a.bottom, b.bottom)) < 1 &&
                   before.left === after.left && before.top === after.top;
        }))()
        """)
        XCTAssertEqual(result as? [Bool], [true, true])
    }

    @MainActor func testMangaWordHighlightSurvivesRubyParagraphScrolling() async throws {
        let viewport = CGSize(width: 744, height: 1133)
        let page = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 744, imageHeight: 1133,
            textBoxes: [MokuroTextBox(left: 600, top: 700, width: 70, height: 70,
                fontSize: 24, vertical: true, lines: [String(repeating: "学校に行く。", count: 180)])])
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let script = try String(contentsOf: url, encoding: .utf8)
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        let cache = MangaPageRenderCache()
        try await load(await cache.htmlFor(page: page,
            config: config(enlarge: false, viewport: viewport, selectionScript: script)), in: browser)

        let marked = try await browser.web.callAsyncJavaScript("""
        const box = document.querySelector('.ocr-box'), p = box.querySelector('p'), manga = window.hoshiManga;
        manga.prepareReveal(box);
        box.classList.add('revealed');
        manga.fitFurigana(box);
        const base = p.querySelector('ruby span').firstChild;
        const selected = manga.selectBaseHit({node: base, offset: 0}, 16);
        window.hoshiSelection.highlightSelection(2);
        function highlighted() {
          const highlights = CSS.highlights.get('hoshi-selection');
          return Array.from(highlights || [], range => range.toString()).join('');
        }
        function highlightFollowsGlyphs() {
          const marks = [...p.querySelectorAll('.manga-word-highlight span')];
          const ranges = [...(CSS.highlights.get('hoshi-selection') ?? [])];
          const glyphs = ranges.flatMap(range => [...range.getClientRects()]);
          return marks.length > 0 && marks.length === glyphs.length && marks.every((mark, i) => {
            const r = mark.getBoundingClientRect();
            return ['left', 'top', 'width', 'height'].every(key => Math.abs(r[key] - glyphs[i][key]) < 1);
          });
        }
        const beforeScroll = highlighted(), alignedBefore = highlightFollowsGlyphs();
        const scrolled = new Promise(resolve => {
          const timeout = setTimeout(() => resolve(false), 1000);
          p.addEventListener('scroll', () => { clearTimeout(timeout); resolve(true); }, {once: true});
        });
        p.scrollLeft = -100;
        p.scrollTop = 100;
        const moved = await scrolled;
        const afterScroll = highlighted(), alignedAfter = highlightFollowsGlyphs();
        manga.clearRevealed();
        return { selected, moved, beforeScroll, afterScroll, alignedBefore, alignedAfter,
          afterDismissal: highlighted(), visibleMarksAfterDismissal: p.querySelectorAll('.manga-word-highlight span').length };
        """, contentWorld: .page)
        let result = try XCTUnwrap(marked as? [String: Any])
        XCTAssertTrue((result["selected"] as? String)?.hasPrefix("学校") ?? false)
        XCTAssertEqual(result["moved"] as? Bool, true)
        XCTAssertEqual(result["beforeScroll"] as? String, "学校")
        XCTAssertEqual(result["afterScroll"] as? String, "学校")
        XCTAssertEqual(result["alignedBefore"] as? Bool, true)
        XCTAssertEqual(result["alignedAfter"] as? Bool, true)
        XCTAssertEqual(result["afterDismissal"] as? String, "")
        XCTAssertEqual(result["visibleMarksAfterDismissal"] as? Int, 0)
    }

    @MainActor func testOldLookupCannotPaintOrClearNewWord() async throws {
        let viewport = CGSize(width: 500, height: 500)
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let script = try String(contentsOf: url, encoding: .utf8)
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        try await load(await MangaPageRenderCache().htmlFor(page: page,
            config: config(viewport: viewport, selectionScript: script)), in: browser)

        let value = try await browser.web.callAsyncJavaScript("""
        const p = document.querySelector('.ocr-box p'), manga = window.hoshiManga;
        p.textContent = '猫。学校。';
        p.closest('.ocr-box').classList.add('revealed');
        const selection = window.hoshiSelection;
        const tap = offset => manga.selectBaseHit({node:p.firstChild, offset}, 16);
        const first = tap(0), firstId = selection.selection.id;
        const second = tap(2), secondId = selection.selection.id;
        const marked = selection.highlightSelection(2, secondId);
        const oldMarked = selection.highlightSelection(1, firstId);
        selection.clearSelection(firstId);
        const text = [...CSS.highlights.get('hoshi-selection')].map(range => range.toString()).join('');
        selection.clearSelection(secondId);
        return {first, second, marked, oldMarked, text, cleared: CSS.highlights.get('hoshi-selection').size === 0};
        """, contentWorld: .page)
        let fields = try XCTUnwrap(value as? [String: Any])
        XCTAssertEqual(fields["first"] as? String, "猫")
        XCTAssertEqual(fields["second"] as? String, "学校")
        XCTAssertEqual(fields["marked"] as? Bool, true)
        XCTAssertEqual(fields["oldMarked"] as? Bool, false)
        XCTAssertEqual(fields["text"] as? String, "学校")
        XCTAssertEqual(fields["cleared"] as? Bool, true)
    }

    /// The bubble under the finger opens, however close a smaller one is. The finger-sized margin
    /// around bubbles is for taps that miss them all.
    @MainActor func testTapInsideABubbleOpensItRatherThanASmallerNeighbour() async throws {
        let viewport = CGSize(width: 500, height: 780)
        let fixture = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 500, imageHeight: 780,
            textBoxes: [
                MokuroTextBox(left: 100, top: 100, width: 80, height: 120, fontSize: 16, vertical: false, lines: ["大"]),
                MokuroTextBox(left: 184, top: 120, width: 9, height: 60, fontSize: 8, vertical: true, lines: ["細"]),
                MokuroTextBox(left: 100, top: 400, width: 80, height: 120, fontSize: 16, vertical: false, lines: ["下"]),
                MokuroTextBox(left: 186, top: 420, width: 30, height: 60, fontSize: 16, vertical: false, lines: ["小"])
            ])
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let script = try String(contentsOf: url, encoding: .utf8)
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        try await load(await MangaPageRenderCache().htmlFor(page: fixture,
            config: config(furigana: false, viewport: viewport, selectionScript: script)), in: browser)
        let value = try await browser.web.callAsyncJavaScript("""
        const manga = window.hoshiManga, boxes = [...document.querySelectorAll('.ocr-box')];
        const named = text => boxes.find(box => box.querySelector('p').textContent.includes(text));
        const open = () => boxes.filter(box => box.classList.contains('revealed')).map(box => box.querySelector('p').textContent.trim()).join('');
        const rect = text => named(text).getBoundingClientRect();
        const large = rect('大'), thin = rect('細'), lower = rect('下'), small = rect('小');
        const results = {gaps: [thin.left - large.right, small.left - lower.right, thin.width]};
        function tap(name, x, y, opened) {
          manga.clearRevealed();
          if (opened) manga.handleTap(rect(opened).left + rect(opened).width / 2, rect(opened).top + rect(opened).height / 2, 16);
          const before = open();
          manga.handleTap(x, y, 16);
          results[name] = opened ? before + '>' + open() : open();
        }
        tap('insideBesideThin', large.right - 10, 150);
        tap('insideEdgeBesideSmall', lower.right - 1, 450);
        tap('insideBesideOpenThin', large.right - 10, 150, '細');
        tap('insideBesideOpenSmall', lower.right - 2, 450, '小');
        tap('insideThin', thin.left + thin.width / 2, 150);
        tap('outsideBesideThin', thin.right + 15, 150);
        tap('outsideBesideSmall', small.right + 6, 450);
        tap('outsideBesideOpenSmall', small.right + 11, 450, '小');
        tap('farOutside', 400, 300);
        return results;
        """, contentWorld: .page)
        let fields = try XCTUnwrap(value as? [String: Any])
        let gaps = try XCTUnwrap(fields["gaps"] as? [Double])
        XCTAssertLessThan(gaps[0], 8, "the thin bubble must be within reach of a tap in the large one")
        XCTAssertLessThan(gaps[1], 7, "the small bubble must be within reach of a tap in the lower one")
        XCTAssertLessThan(gaps[2], 10, "a bubble this thin takes the widest margin")
        XCTAssertEqual(fields["insideBesideThin"] as? String, "大")
        XCTAssertEqual(fields["insideEdgeBesideSmall"] as? String, "下")
        XCTAssertEqual(fields["insideBesideOpenThin"] as? String, "細>大")
        XCTAssertEqual(fields["insideBesideOpenSmall"] as? String, "小>下")
        // Taps on or just outside a bubble still find it.
        XCTAssertEqual(fields["insideThin"] as? String, "細")
        XCTAssertEqual(fields["outsideBesideThin"] as? String, "細")
        XCTAssertEqual(fields["outsideBesideSmall"] as? String, "小")
        XCTAssertEqual(fields["outsideBesideOpenSmall"] as? String, "小>小")
        XCTAssertEqual(fields["farOutside"] as? String, "")
    }

    @MainActor func testTappingVisibleRubyScrollsItsClippedBaseIntoView() async throws {
        let viewport = CGSize(width: 500, height: 500)
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let script = try String(contentsOf: url, encoding: .utf8)
        let browser = try MangaTestBrowser(viewport: viewport)
        defer { browser.close() }
        try await load(await MangaPageRenderCache().htmlFor(page: page,
            config: config(viewport: viewport, selectionScript: script)), in: browser)

        let value = try await browser.web.callAsyncJavaScript("""
        const frame = document.querySelector('.frame'), box = document.querySelector('.ocr-box');
        Object.assign(frame.style, {width:'500px', height:'500px'});
        box.className = 'ocr-box vertical revealed has-furigana furigana-scroll';
        box.style.cssText = 'left:150px;top:100px;width:80px;height:180px;font-size:24px';
        const p = box.querySelector('p'), manga = window.hoshiManga;
        p.innerHTML = Array(40).fill('<ruby><span>学校</span><rt>がっこう</rt></ruby>だ').join(String.fromCharCode(10));
        const clip = p.getBoundingClientRect();
        const overlaps = (a, b) => a.left < b.right && a.right > b.left && a.top < b.bottom && a.bottom > b.top;
        const ranges = document.createRange();
        const annotations = [...p.querySelectorAll('rt')];
        for (let offset = 0; offset < 80; offset++) {
          p.scrollLeft = -offset;
          for (const rt of annotations) {
            const annotation = rt.getBoundingClientRect();
            if (!overlaps(annotation, clip)) continue;
            const base = rt.previousElementSibling.firstChild;
            ranges.selectNodeContents(base);
            if (overlaps(ranges.getBoundingClientRect(), clip)) continue;
            const x = Math.max(clip.left + 0.1, Math.min(clip.right - 0.1, (annotation.left + annotation.right) / 2));
            const y = Math.max(clip.top + 0.1, Math.min(clip.bottom - 0.1, (annotation.top + annotation.bottom) / 2));
            const hit = manga.annotationBaseHit(box, x, y);
            if (hit?.node !== base) continue;
            const selected = manga.handleTap(x, y, 16);
            window.hoshiSelection.highlightSelection(2);
            const marked = [...(CSS.highlights.get('hoshi-selection') ?? [])];
            return {selected, word: marked.map(range => range.toString()).join(''),
              glyphVisible: marked.some(range => [...range.getClientRects()].some(rect => overlaps(rect, clip)))};
          }
        }
        return {selected: null, word: null, glyphVisible: false};
        """, contentWorld: .page)
        let fields = try XCTUnwrap(value as? [String: Any])
        XCTAssertTrue((fields["selected"] as? String)?.hasPrefix("学校") == true, String(describing: fields))
        XCTAssertEqual(fields["word"] as? String, "学校")
        XCTAssertEqual(fields["glyphVisible"] as? Bool, true)
    }

    @MainActor func testMangaLookupTracksBubbleAndDocumentAcrossAsyncPaintAndViewportChanges() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let controller = MangaWebViewController()
        let ready = expectation(description: "Initial page ready")
        var onReady: (() -> Void)? = { ready.fulfill() }
        var resumeLookup: CheckedContinuation<Void, Never>?
        let lookupPending = expectation(description: "First dictionary lookup is pending")
        var onLookupEnd: ((Bool) -> Void)?
        var onDismiss: (() -> Void)?
        let host = UIHostingController(rootView: MangaReaderWebView(controller: controller, backgroundColor: .black,
            onNavigate: { _ in }, onTextSelected: { selection, highlight in
                let cat = selection.text == "猫"
                if cat {
                    await withCheckedContinuation { continuation in
                        resumeLookup = continuation
                        lookupPending.fulfill()
                    }
                }
                let marked = await highlight(cat ? 1 : 2, "")
                onLookupEnd?(marked)
            }, onTapOutside: {}, onAskAi: { _, _, _ in }, onCopy: { _, _ in },
            onPageReady: { _ in onReady?() }, pageTurnEnabled: false,
            onLookupDismissed: { onDismiss?() }).ignoresSafeArea())
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            resumeLookup?.resume()
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let script = try String(contentsOf: url, encoding: .utf8)
        let fixture = MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 500, imageHeight: 780,
            textBoxes: [
                MokuroTextBox(left: 100, top: 140, width: 140, height: 80, fontSize: 34, vertical: false, lines: ["猫"]),
                MokuroTextBox(left: 200, top: 300, width: 140, height: 80, fontSize: 34, vertical: false, lines: ["学校"])
            ])
        let html = await MangaPageRenderCache().htmlFor(page: fixture,
            config: config(furigana: false, viewport: window.bounds.size, selectionScript: script))
        controller.load(html: html, allowedImagePaths: [])
        await fulfillment(of: [ready], timeout: 10)
        onReady = nil

        func findWebView(_ view: UIView) -> WKWebView? {
            (view as? WKWebView) ?? view.subviews.lazy.compactMap(findWebView).first
        }
        let web = try XCTUnwrap(findWebView(host.view))
        func tap(_ index: Int) async throws -> String? {
            try await web.callAsyncJavaScript("""
            const p = document.querySelectorAll('.ocr-box p')[index];
            const range = document.createRange();
            range.setStart(p.firstChild, 0);
            range.setEnd(p.firstChild, 1);
            const r = range.getBoundingClientRect();
            return window.hoshiManga.handleTap(r.left + r.width / 2, r.top + r.height / 2, 16);
            """, arguments: ["index": index], contentWorld: .page) as? String
        }
        func markedWord() async throws -> String? {
            try await web.evaluateJavaScript("""
            [...(CSS.highlights.get('hoshi-selection') ?? [])].map(range => range.toString()).join('')
            """) as? String
        }

        let catRevealed = try await tap(0)
        let catTapped = try await tap(0)
        XCTAssertEqual(catRevealed, "__revealed__")
        XCTAssertEqual(catTapped, "猫")
        await fulfillment(of: [lookupPending], timeout: 5)
        let invalidated = expectation(description: "Changing bubbles dismisses the pending lookup")
        onDismiss = { invalidated.fulfill() }
        let schoolRevealed = try await tap(1)
        XCTAssertEqual(schoolRevealed, "__revealed__")
        await fulfillment(of: [invalidated], timeout: 5)
        onDismiss = { XCTFail("Unexpected lookup dismissal") }
        let oldLookupFinished = expectation(description: "Old lookup cannot present")
        onLookupEnd = { painted in
            XCTAssertFalse(painted)
            oldLookupFinished.fulfill()
        }
        try XCTUnwrap(resumeLookup).resume()
        resumeLookup = nil
        await fulfillment(of: [oldLookupFinished], timeout: 5)

        let newLookupFinished = expectation(description: "New lookup presents only after highlighting")
        onLookupEnd = { painted in
            XCTAssertTrue(painted)
            newLookupFinished.fulfill()
        }
        let schoolTapped = try await tap(1)
        XCTAssertEqual(schoolTapped, "学校")
        await fulfillment(of: [newLookupFinished], timeout: 5)
        controller.restoreViewport(MangaViewportState(zoomScale: 1.4, offsetX: 12, offsetY: 30))
        XCTAssertGreaterThan(try XCTUnwrap(controller.captureViewport()).zoomScale, 1.2)
        let afterLayout = try await markedWord()
        XCTAssertEqual(afterLayout, "学校", "An unrelated viewport adjustment must keep the highlighted word")

        let reloaded = expectation(description: "Replacement page ready")
        let closedOnReload = expectation(description: "Replacing the document dismisses its lookup")
        onReady = { reloaded.fulfill() }
        onDismiss = { closedOnReload.fulfill() }
        controller.reissueCurrentPage()
        controller.reissueCurrentPage()
        await fulfillment(of: [closedOnReload, reloaded], timeout: 10)
        let afterReload = try await markedWord()
        XCTAssertEqual(afterReload, "")
    }

    func testImageLoaderRejectsAnObsoleteBooksNamespace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("page.png"))
        let previous = MangaImageLoader(), current = MangaImageLoader()
        await previous.configure(root: root, declaredPaths: ["page.png"])
        await current.configure(root: root, declaredPaths: ["page.png"])
        let obsoleteSource = await previous.source(relativePath: "page.png")
        let obsoleteURL = try XCTUnwrap(obsoleteSource.flatMap { URL(string: $0.url) })
        do {
            _ = try await current.image(for: obsoleteURL, allowedPaths: ["page.png"])
            XCTFail("an old document must not request bytes from the new book through an identical relative path")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .noPermissionsToReadFile)
        }
        let source = await current.source(relativePath: "page.png")
        let url = try XCTUnwrap(source.flatMap { URL(string: $0.url) })
        let bytes = try await current.image(for: url, allowedPaths: ["page.png"])
        XCTAssertEqual(bytes, Data([1, 2, 3]))
    }

    func testHTMLCacheRevalidatesReplacedImageVersions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("fixture.png")
        try Data([1, 2, 3]).write(to: file)
        let loader = MangaImageLoader()
        await loader.configure(root: root, declaredPaths: ["fixture.png"])
        let cache = MangaPageRenderCache(imageLoader: loader)
        let first = await cache.htmlFor(page: page, config: config())
        try Data([4, 5]).write(to: file)
        let replaced = await cache.htmlFor(page: page, config: config())
        XCTAssertNotEqual(first, replaced)
        let repeated = await cache.htmlFor(page: page, config: config())
        XCTAssertEqual(replaced, repeated)
    }

    @MainActor private func load(_ html: String, in browser: MangaTestBrowser) async throws {
        let finished = expectation(description: "Manga document loaded")
        browser.finished = finished
        browser.failure = nil
        browser.loaded = false
        browser.web.loadHTMLString(html, baseURL: URL(string: MangaPageHtml.baseURLString))
        await fulfillment(of: [finished], timeout: 15)
        if let error = browser.failure { throw error }
        guard browser.loaded else { throw URLError(.timedOut) }
    }
}

/// WebKit suspends detached views. Host one live view and serve the same custom scheme as the
/// reader so neither document navigation nor the image fixture relies on an unhandled URL.
@MainActor private final class MangaTestBrowser: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let web: WKWebView
    private let window: UIWindow
    private weak var previous: UIWindow?
    var finished: XCTestExpectation?
    var failure: Error?
    var loaded = false
    var translationTapped: ((String, String) -> Void)?
    var copyTapped: ((String) -> Void)?

    init(viewport: CGSize) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.windows.first(where: \.isKeyWindow)
        window = UIWindow(windowScene: scene)
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.setURLSchemeHandler(MangaTestImageScheme(), forURLScheme: MangaImageScheme.scheme)
        web = WKWebView(frame: CGRect(origin: .zero, size: viewport), configuration: config)
        super.init()
        web.scrollView.contentInsetAdjustmentBehavior = .never
        config.userContentController.add(self, name: "hoshiManga")
        config.userContentController.add(self, name: "hoshiMangaAi")
        config.userContentController.add(self, name: "hoshiMangaClipboard")
        config.userContentController.add(self, name: "textSelected")
        web.navigationDelegate = self
        let host = UIViewController()
        host.view.addSubview(web)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
    }

    func close() {
        web.stopLoading()
        web.navigationDelegate = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: "hoshiManga")
        web.configuration.userContentController.removeScriptMessageHandler(forName: "hoshiMangaAi")
        web.configuration.userContentController.removeScriptMessageHandler(forName: "hoshiMangaClipboard")
        web.configuration.userContentController.removeScriptMessageHandler(forName: "textSelected")
        web.removeFromSuperview()
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKeyAndVisible()
    }
    private func finish() { finished?.fulfill(); finished = nil }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "hoshiMangaClipboard", let body = message.body as? [String: Any],
           let text = body["text"] as? String {
            copyTapped?(text)
        }
        if message.name == "hoshiMangaAi", let body = message.body as? [String: Any],
           let text = body["text"] as? String, let block = body["blockId"] as? String {
            translationTapped?(text, block)
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true; finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failure = error; finish()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failure = error; finish()
    }
}

@MainActor private final class MangaTestImageScheme: NSObject, WKURLSchemeHandler {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, url.lastPathComponent == "fixture.png" else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        urlSchemeTask.didReceive(URLResponse(url: url, mimeType: "image/png", expectedContentLength: png.count, textEncodingName: nil))
        urlSchemeTask.didReceive(png)
        urlSchemeTask.didFinish()
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}
