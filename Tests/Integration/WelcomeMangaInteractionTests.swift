// SPDX-License-Identifier: GPL-3.0-or-later

import CHoshiDicts
import CxxStdlib
import Foundation
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Sui_Manga

nonisolated final class WelcomeMangaInteractionTests: XCTestCase {
    /// Exercise WebKit's production reload delegate without killing a process. A lookup
    /// from the old page may complete after the new page reuses the same selection ID.
    @MainActor func testSyntheticRapidMangaTapsRejectDelayedHighlightsAfterProcessLoss() async throws {
        let reader = try WelcomeReader()
        defer { reader.close() }
        try await reader.installSyntheticPage()
        try await reader.load(page: 0, welcome: false)
        let web = try reader.web

        func tap(_ offsets: [Int]) async throws -> Int {
            let value = try await web.callAsyncJavaScript("""
                const node = document.querySelector('[data-hoshi-block="p0b0"] p').firstChild;
                const range = document.createRange();
                for (const offset of offsets) {
                    range.setStart(node, offset); range.setEnd(node, offset + 1);
                    const r = range.getBoundingClientRect();
                    window.hoshiManga.handleTap(r.x + r.width/2, r.y + r.height/2, 16);
                    if (window.hoshiSelection.selection?.startOffset !== offset) return -1;
                }
                return window.hoshiSelection.selection.id;
                """, arguments: ["offsets": offsets], contentWorld: .page)
            return try XCTUnwrap(value as? Int)
        }
        func checkMark(_ word: String) async throws {
            let visible = try await web.callAsyncJavaScript("""
                const selection = [...(CSS.highlights.get('hoshi-selection') || [])];
                const marks = document.querySelectorAll('.manga-word-highlight span');
                if (marks.length !== 1 || !marks[0].getBoundingClientRect().width) return null;
                return selection.map(range => range.toString()).join('');
                """, contentWorld: .page)
            XCTAssertEqual(visible as? String, word)
        }

        try await reader.reveal("p0b0")
        let started = expectation(description: "First lookup reached the native bridge")
        var delayed: ((Int, String) async -> Bool)?
        reader.onSelection = { selection, highlight in
            XCTAssertEqual(selection.mangaWordContext?.offset, 0)
            delayed = highlight
            started.fulfill()
        }
        let firstID = try await tap([0])
        XCTAssertGreaterThan(firstID, 0)
        await fulfillment(of: [started], timeout: 5)
        let lateReply = try XCTUnwrap(delayed)
        let previous = reader.controller.loadToken
        web.navigationDelegate?.webViewWebContentProcessDidTerminate?(web)
        XCTAssertGreaterThan(reader.controller.loadToken, previous)
        try await reader.waitForPage(0)
        XCTAssertTrue(try reader.web === web)
        try await reader.assertNoActions()
        try await reader.reveal("p0b0")
        let fresh = expectation(description: "First lookup after recovery painted")
        reader.onSelection = { selection, highlight in
            XCTAssertEqual(selection.mangaWordContext?.offset, 1)
            let painted = await highlight(1, "")
            XCTAssertTrue(painted)
            fresh.fulfill()
        }
        let nextID = try await tap([1])
        XCTAssertEqual(firstID, nextID, "The reload must exercise a reused selection ID")
        await fulfillment(of: [fresh], timeout: 5)
        let stale = await lateReply(2, "")
        XCTAssertFalse(stale, "The old document must not overwrite a new selection")
        try await checkMark("犬")

        // Burst calls share one document and use real glyph geometry. A native
        // callback can be superseded before it runs, so wait for the final tap.
        for _ in 0..<3 {
            let final = expectation(description: "Newest selection survived the burst")
            reader.onSelection = { selection, highlight in
                let painted = await highlight(1, "")
                if painted && selection.mangaWordContext?.offset == 2 { final.fulfill() }
            }
            let lastID = try await tap((0..<32).map { $0 % 2 } + [2])
            XCTAssertGreaterThan(lastID, nextID)
            await fulfillment(of: [final], timeout: 5)
            try await checkMark("鳥")
        }
        XCTAssertEqual(reader.artworkTaps, 0)
    }

    /// Use the shipped OCR and glossary even on a machine with no installed dictionaries.
    /// Tapping 語 has to send the offset of that glyph, then paint back to the start of 単語.
    @MainActor func testWelcomeWordLookupFromEitherGlyphAndSingleTapAfterReload() async throws {
        let reader = try WelcomeReader()
        defer { reader.close() }
        try await reader.install()
        for (attempt, offset) in [1, 0].enumerated() {
            try await reader.load(page: 0, singleTap: attempt == 1)
            let selection = expectation(description: "Offline lookup painted")
            var tap: SelectionData?
            reader.onSelection = { data, highlight in
                tap = data
                let candidate = await data.mangaWordContext?.containingWord(scan: data.text, limit: 16)
                let result = await WelcomeGlossary.supplement(LookupSnapshot(results: [], styles: [:]),
                    from: reader.glossary, text: candidate?.word ?? data.text, maxResults: 4, scanLength: 16)
                let matched = result.results.first.map { cxxStringToSwift($0.matched) } ?? ""
                XCTAssertEqual(matched, "単語")
                let painted = await highlight(matched.unicodeScalars.count, candidate?.prefix ?? "")
                XCTAssertTrue(painted)
                selection.fulfill()
            }
            if attempt == 0 {
                try await reader.reveal("p0b2")
                XCTAssertNil(tap)
            }
            let value = try await reader.web.callAsyncJavaScript("""
                const node = document.querySelector('[data-hoshi-block="p0b2"] p').firstChild;
                const range = document.createRange();
                range.setStart(node, offset); range.setEnd(node, offset + 1);
                const r = range.getBoundingClientRect();
                const clientX = r.x + r.width/2, clientY = r.y + r.height/2;
                document.dispatchEvent(new MouseEvent('click', {clientX, clientY, bubbles:true}));
                return [clientX, clientY];
                """, arguments: ["offset": offset], contentWorld: .page)
            await fulfillment(of: [selection], timeout: 8)
            reader.onSelection = nil
            let point = try XCTUnwrap(value as? [Double])
            let data = try XCTUnwrap(tap)
            XCTAssertEqual(data.mangaWordContext?.id, "p0b2")
            XCTAssertEqual(data.mangaWordContext?.offset, offset)
            XCTAssertEqual(data.verticalBlock, true)
            let glyph = try XCTUnwrap(data.mangaGlyphRect)
            XCTAssertTrue(glyph.contains(CGPoint(x: point[0], y: point[1])))
            XCTAssertTrue(try XCTUnwrap(data.mangaBubbleRect).intersects(glyph))
            let marked = try await reader.web.evaluateJavaScript("""
                [...CSS.highlights.get('hoshi-selection')].map(r => r.toString()).join('')
                """)
            XCTAssertEqual(marked as? String, "単語")
            // Check the visible overlay as well. WebKit can retain a CSS range after it
            // stops drawing, and the printed example should only hide during the lookup.
            try await reader.assertExampleCovered(true)
            reader.controller.clearWordSelection()
            try await reader.assertExampleCovered(false)
        }
    }

    /// A diagonal drag, a cancelled touch and multiple fingers must never trigger the
    /// same action as a tap. WebKit may also deliver a compatibility click after touchend.
    @MainActor func testWelcomeGestureCancellationAndDuplicateClickSuppression() async throws {
        let reader = try WelcomeReader()
        defer { reader.close() }
        try await reader.install()
        try await reader.load(page: 0)
        let state = try await reader.web.callAsyncJavaScript("""
            const box = document.querySelector('[data-hoshi-block="p0b2"]');
            const r = box.getBoundingClientRect();
            const point = {clientX:r.x + r.width/2, clientY:r.y + r.height/2};
            const send = (type, touches, changedTouches = [point]) => {
                const event = new Event(type, {bubbles:true, cancelable:true});
                Object.defineProperties(event, {touches:{value:touches}, changedTouches:{value:changedTouches}});
                box.dispatchEvent(event);
            };
            const observed = [];
            function record() {
                observed.push([document.querySelectorAll('.ocr-box.revealed').length,
                    document.querySelectorAll('.ocr-actions.is-visible').length,
                    window.hoshiSelection.selection ? 1 : 0]);
            }
            send('touchstart', [point]);
            send('touchend', [], [{clientX:point.clientX + 13, clientY:point.clientY + 13}]);
            record();
            send('touchstart', [point]); send('touchcancel', []); send('touchend', []);
            record();
            send('touchstart', [point]); send('touchstart', [point,point]);
            send('touchend', [point]); send('touchend', []);
            record();
            send('touchstart', [point]); send('touchend', []);
            record();
            // A second click elsewhere would dismiss this reveal if it leaked through.
            document.dispatchEvent(new MouseEvent('click', {clientX:1,clientY:1,bubbles:true}));
            record();
            return observed;
            """, contentWorld: .page)
        XCTAssertEqual(state as? [[Int]], [[0,0,0], [0,0,0], [0,0,0], [1,1,0], [1,1,0]])
        // Native callbacks are ordered. The copy event is a barrier for all prior reveals.
        let copied = expectation(description: "Copy the untouched OCR, once")
        reader.onCopy = { text, block in
            XCTAssertEqual(block, "p0b2")
            XCTAssertEqual(text, "単語をタップ！\nこんなふうに\n出るよ！")
            copied.fulfill()
        }
        try await reader.press(".ocr-copy-btn", result: "__copied__")
        await fulfillment(of: [copied], timeout: 5)
        XCTAssertEqual(reader.revealedBlocks, ["p0b2"])
        XCTAssertEqual(reader.artworkTaps, 0)
        try await reader.assertNoActions()
    }

    @MainActor func testZoomedPanDoesNotDispatchTapOrCompatibilityClick() async throws {
        let reader = try WelcomeReader()
        defer { reader.close() }
        try await reader.install()
        try await reader.load(page: 0)
        let state = try await reader.web.callAsyncJavaScript("""
            const host = window.hoshiManga;
            const box = document.querySelector('[data-hoshi-block="p0b2"]');
            const r = box.getBoundingClientRect();
            const point = (dx = 0) => ({clientX:r.x + r.width/2 + dx, clientY:r.y + r.height/2});
            function send(type, dx = 0) {
                const event = new Event(type, {bubbles:true, cancelable:true});
                const contacts = [point(dx)];
                Object.defineProperties(event, {touches:{value:type === 'touchend' ? [] : contacts},
                    changedTouches:{value:contacts}});
                box.dispatchEvent(event);
            }
            const observed = [];
            function record() {
                observed.push(document.querySelectorAll('.ocr-box.revealed').length);
            }
            host.setHostViewport(4, 40, 80, 0);
            send('touchstart', -10); send('touchend'); // 40 host points
            box.dispatchEvent(new MouseEvent('click', {...point(), bubbles:true}));
            record();
            send('touchstart'); host.setHostViewport(4, 40, 108, 0); send('touchend');
            record();
            send('touchstart'); send('touchmove', 10); send('touchend');
            record();
            send('touchstart', -3); send('touchend'); // 12 host points, still a tap
            record();
            return observed;
            """, contentWorld: .page)
        XCTAssertEqual(state as? [Int], [0, 0, 0, 1])
    }

    /// Exercise both action bridges on different sides of the same live spread.
    @MainActor func testWelcomeSpreadCopyAndOfflineLessonUseTheVisibleBubbleOnly() async throws {
        let reader = try WelcomeReader()
        defer { reader.close() }
        try await reader.install()
        try await reader.load(page: 0, spread: true)
        let copied = expectation(description: "Second-page copy strips ruby")
        reader.onCopy = { text, block in
            XCTAssertEqual(block, WelcomeManga.furiganaBlock)
            XCTAssertEqual(text, "設定で、\nすべての漢字に\nふりがなを\nつけられるよ！")
            copied.fulfill()
        }
        try await reader.reveal(WelcomeManga.furiganaBlock)
        let ruby = try await reader.web.evaluateJavaScript("document.querySelectorAll('.revealed rt').length")
        XCTAssertGreaterThan(try XCTUnwrap(ruby as? Int), 0)
        try await reader.press(".ocr-copy-btn", result: "__copied__")
        await fulfillment(of: [copied], timeout: 5)
        try await reader.assertNoActions()

        try await reader.reveal(WelcomeManga.translationBlock)
        try await reader.reveal("p0b0")
        let hidden = try await reader.web.evaluateJavaScript("""
            !document.querySelector('.ocr-lesson-btn').offsetWidth &&
            document.querySelector('.ocr-actions.is-visible').dataset.blockId === 'p0b0'
            """)
        XCTAssertEqual(hidden as? Bool, true)
        let translated = expectation(description: "Only the built-in lesson can open a translation")
        reader.onTranslation = { text, block in
            XCTAssertEqual(block, WelcomeManga.translationBlock)
            XCTAssertEqual(text, WelcomeManga.lesson.bubbleText)
            translated.fulfill()
        }
        try await reader.reveal(WelcomeManga.translationBlock)
        try await reader.press(".ocr-lesson-btn", result: "__ai__")
        await fulfillment(of: [translated], timeout: 5)
        XCTAssertEqual(reader.revealedBlocks, ["p1b1", "p1b3", "p0b0", "p1b3"])
        try await reader.assertNoActions()
    }

    /// Calculate the middle of each printed page independently of the WebKit crop code.
    /// Left-to-right DOM order must never reverse the page numbers in a Japanese spread.
    @MainActor func testZoomedSpreadPansToEitherOriginalAndNextPageStartsFitted() async throws {
        let reader = try WelcomeReader()
        defer { reader.close() }
        try await reader.install()
        try await reader.load(page: 0, spread: true)
        let size = try reader.web.bounds.size
        let width = Double(size.width), height = Double(size.height)
        // Use the decoded image sizes as the reference, independently of the OCR
        // dimensions used by the production crop. The artwork can change resolution.
        let decoded = try await reader.web.evaluateJavaScript("""
            [...document.images].filter(image => image.matches('.page-image'))
                .map(image => [image.naturalWidth, image.naturalHeight])
            """)
        let dimensions = try XCTUnwrap(decoded as? [[Double]])
        let original = try XCTUnwrap(dimensions.first)
        XCTAssertEqual(dimensions, [original, original])
        let imageWidth = original[0], imageHeight = original[1]
        let pageWidth = min(floor((width - 2) / 2), height * imageWidth / imageHeight)
        for index in [0, 1] {
            // Restore through the real reload path, which waits for WebKit to
            // settle its initial viewport before applying native zoom and pan.
            try await reader.load(page: 0, spread: true, preserving: MangaViewportState(
                zoomScale: 1.5, offsetX: index == 0 ? width / 2 : 0, offsetY: height / 4))
            let view = try XCTUnwrap(reader.controller.captureViewport())
            XCTAssertTrue(reader.controller.isZoomedOrScrollable)
            XCTAssertEqual(view.zoomScale, 1.5, accuracy: 0.02)
            XCTAssertEqual(view.offsetX, index == 0 ? width / 2 : 0, accuracy: 2)
            let sourceCenter = width / 2 + (index == 0 ? 1 : -1) * (pageWidth + 2) / 2
            let x = Int((sourceCenter * view.zoomScale - view.offsetX).rounded())
            let y = Int((height / 2 * view.zoomScale - view.offsetY).rounded())
            // Start in the bottom right to exercise reverse-direction drags.
            let drag = try XCTUnwrap(normalizedMangaScreenshotCropRect(
                startX: CGFloat(x + 36), startY: CGFloat(y + 32), endX: CGFloat(x - 36), endY: CGFloat(y - 32),
                containerWidth: Int(width), containerHeight: Int(height)))
            let result = await reader.controller.imageCropRect(for: drag)
            let crop = try XCTUnwrap(result)
            XCTAssertEqual(crop.pageIndex, index)
            let pixelsPerPoint = imageWidth / (view.zoomScale * pageWidth)
            XCTAssertEqual(Double(crop.left + crop.right) / 2, imageWidth / 2, accuracy: 2 * pixelsPerPoint + 1)
            XCTAssertEqual(Double(crop.top + crop.bottom) / 2, imageHeight / 2, accuracy: 2 * pixelsPerPoint + 1)
            XCTAssertEqual(Double(crop.width), 72 * pixelsPerPoint, accuracy: 2)
            XCTAssertEqual(Double(crop.height), 64 * pixelsPerPoint, accuracy: 2)
        }
        try await reader.load(page: 2)
        let fit = try XCTUnwrap(reader.controller.captureViewport())
        XCTAssertEqual(fit.zoomScale, 1, accuracy: 0.01)
        XCTAssertEqual(fit.offsetX, 0, accuracy: 1)
        XCTAssertEqual(fit.offsetY, 0, accuracy: 1)
        XCTAssertFalse(reader.controller.isZoomedOrScrollable)
        try await reader.reveal("p2b0")
    }
}

/// A live reader with its production script handlers, image scheme and render cache. Both
/// the book and the glossary stay in a temporary directory, outside the user's library.
@MainActor private final class WelcomeReader {
    let controller = MangaWebViewController()
    private let window: UIWindow
    private weak var previous: UIWindow?
    private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var pages: [MokuroPage] = []
    private let loader = MangaImageLoader()
    private lazy var cache = MangaPageRenderCache(imageLoader: loader)
    private var dictionaries: URL { scratch.appendingPathComponent("Dictionaries/Term") }
    var glossary: URL { dictionaries.appendingPathComponent(TutorialManga.glossaryTitle) }
    var web: WKWebView {
        get throws {
            func find(_ view: UIView) -> WKWebView? {
                (view as? WKWebView) ?? view.subviews.lazy.compactMap(find).first
            }
            return try XCTUnwrap(find(window))
        }
    }
    var onSelection: ((SelectionData, @escaping (Int, String) async -> Bool) async -> Void)?
    var onCopy: ((String, String?) -> Void)?
    var onTranslation: ((String, String?) -> Void)?
    var revealedBlocks: [String] = []
    var artworkTaps = 0

    init() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.windows.first(where: \.isKeyWindow)
        window = UIWindow(windowScene: scene)
    }

    func close() {
        onSelection = nil
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKeyAndVisible()
        try? FileManager.default.removeItem(at: scratch)
    }

    func install() async throws {
        let books = scratch.appendingPathComponent("Books")
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        let book = try await TutorialManga.install(manga: XCTUnwrap(NSDataAsset(name: "SeiunWelcome")?.data),
            glossary: XCTUnwrap(NSDataAsset(name: "SeiunWelcomeGlossary")?.data), books: books, dictionaries: dictionaries)
        let root = books.appendingPathComponent(try XCTUnwrap(book.folder))
        pages = try MokuroBookParser.shared.parse(bookRoot: root).pages
        guard pages.count == 3 else { throw CocoaError(.fileReadCorruptFile) }
        await attach(root: root)
    }

    func installSyntheticPage() async throws {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 900), format: format).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 900))
        }
        try data.write(to: scratch.appendingPathComponent("fixture.png"))
        let block = MokuroTextBox(left: 120, top: 360, width: 360, height: 180, fontSize: 80,
                                  vertical: false, lines: ["猫犬鳥"])
        pages = [MokuroPage(index: 0, imagePath: "fixture.png", imageWidth: 600, imageHeight: 900, textBoxes: [block])]
        await attach(root: scratch)
    }

    private func attach(root: URL) async {
        controller.bookRootForScheme = root
        controller.imageLoader = loader
        await loader.configure(root: root, declaredPaths: Set(pages.map { $0.imagePath.trimmingPrefixSlash() }))
        let view = MangaReaderWebView(controller: controller, backgroundColor: .black,
            onNavigate: { _ in XCTFail("Unexpected page turn") },
            onTextSelected: { [weak self] selection, highlight in
                guard let handle = self?.onSelection else { return XCTFail("Unexpected lookup") }
                await handle(selection, highlight)
            },
            onTapOutside: { [weak self] in self?.artworkTaps += 1 },
            onAskAi: { [weak self] text, block, _ in
                guard let handle = self?.onTranslation else { return XCTFail("Unexpected translation") }
                handle(text, block)
            },
            onCopy: { [weak self] text, block in
                guard let handle = self?.onCopy else { return XCTFail("Unexpected copy") }
                handle(text, block)
            },
            onPageReady: { _ in },
            onBubbleRevealed: { [weak self] _, block in self?.revealedBlocks.append(block ?? "") })
        let host = UIHostingController(rootView: view.ignoresSafeArea())
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
    }

    func load(page: Int, spread: Bool = false, singleTap: Bool = false, preserving: MangaViewportState? = nil,
              welcome: Bool = true) async throws {
        let script = try XCTUnwrap(Bundle.main.url(forResource: "selection", withExtension: "js"))
        let size = try web.bounds.size
        let config = MangaPageRenderConfig(backgroundCssColor: "#000", scanNonJapaneseText: false,
            viewportCssWidth: Int(size.width), viewportCssHeight: Int(size.height),
            singleTapLookup: singleTap, useNotoSansJpFont: false, showActionButtons: true,
            selectionScript: try String(contentsOf: script, encoding: .utf8),
            showCopyButton: true, showTranslationButton: false, showFurigana: false, welcomeManga: welcome)
        let left = spread ? pages[page + 1] : nil
        let paths = [pages[page], left].compactMap { $0 }.map { $0.imagePath.trimmingPrefixSlash() }
        await loader.setWindow(paths)
        let html = await cache.htmlFor(page: pages[page], leftPage: left, config: config)
        controller.load(html: html, allowedImagePaths: Set(paths), preservingViewport: preserving)
        try await waitForPage(page, spread: spread)
    }

    func waitForPage(_ page: Int, spread: Bool = false) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !controller.isCurrentPageReady {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(25))
        }
        let decoded = try await web.callAsyncJavaScript("""
            const images = [...document.querySelectorAll('img.page-image')];
            await Promise.all(images.map(image => image.decode()));
            return images.map(image => Number(image.closest('.frame').dataset.pageIndex));
            """, contentWorld: .page)
        XCTAssertEqual(decoded as? [Int], spread ? [page + 1, page] : [page])
        try await settle()
    }

    func settle() async throws {
        _ = try await web.callAsyncJavaScript("""
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            return true;
            """, contentWorld: .page)
    }

    func reveal(_ block: String) async throws {
        try await press("[data-hoshi-block=\"\(block)\"]", result: "__revealed__")
    }

    func press(_ selector: String, result: String) async throws {
        let response = try await web.callAsyncJavaScript("""
            const target = document.querySelector(selector);
            const r = target.getBoundingClientRect();
            if (!r.width || !r.height) return 'invisible ' + selector;
            return window.hoshiManga.handleTap(r.x + r.width/2, r.y + r.height/2, 16);
            """, arguments: ["selector": selector], contentWorld: .page)
        XCTAssertEqual(response as? String, result, selector)
    }

    func assertNoActions() async throws {
        let cleared = try await web.evaluateJavaScript("""
            !document.querySelector('.ocr-box[aria-pressed=true], .ocr-actions.is-visible, .manga-word-highlight')
            """)
        XCTAssertEqual(cleared as? Bool, true)
    }

    func assertExampleCovered(_ covered: Bool) async throws {
        let state = try await web.evaluateJavaScript("""
            (() => {
                const layer = document.querySelector('.welcome-page');
                const marks = [...layer.querySelectorAll('.manga-word-highlight > span')];
                return [getComputedStyle(layer, '::before').content !== 'none',
                    marks.some(m => m.offsetWidth > 0 && m.offsetHeight > 0 &&
                        getComputedStyle(m).backgroundColor === 'rgb(255, 212, 0)')];
            })()
            """)
        XCTAssertEqual(state as? [Bool], [covered, covered])
    }
}
