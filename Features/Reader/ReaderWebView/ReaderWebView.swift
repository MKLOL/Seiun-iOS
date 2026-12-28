//
//  ReaderWebView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import WebKit
import SwiftUI
import UIKit

enum NavigationDirection {
    case forward
    case backward
}

struct SelectionData {
    let text: String
    let sentence: String
    let rect: CGRect
    var normalizedOffset: Int?
    /// The tapped OCR block's true writing orientation (manga only, from the mokuro data).
    /// `nil` when the source can't report it — callers fall back to the rect-aspect heuristic.
    var verticalBlock: Bool?
    var mangaBubbleRect: CGRect?
    var mangaGlyphRect: CGRect?
    var mangaLookupOnRight: Bool?
    var mangaWordContext: MangaWordContext?
    var precedingText: String = ""
}

struct HighlightData {
    let id: UUID
    let start: Int
    let offset: Int
    let text: String
}

enum WebViewCommand {
    case loadChapter(url: URL, progress: Double, fragment: String?, sasayakiCues: String? = nil, highlights: String? = nil, sentenceAnchors: String? = nil)
    case restoreProgress(Double)
    case jumpToFragment(String)
    case clearSelection
    case updateTextColor(String?)
    case updateSasayakiColors(textHex: String, backgroundHex: String)
    case applySasayakiCues(String, completion: (() -> Void)? = nil)
    case highlightSasayakiCue(id: String, reveal: Bool)
    case clearSasayakiCue
    case removeHighlight(String)
}

@Observable
@MainActor
class WebViewBridge {
    private(set) var chapterURL: URL?
    private(set) var progress: Double = 0
    /// Where in the chapter a link leads, until the page has gone there and saved its place.
    private(set) var fragment: String?
    private(set) var sasayakiCues: String?
    private(set) var highlights: String?
    /// JSON `[{id, start, len, text}]` for the current chapter's pre-translated sentences.
    private(set) var sentenceAnchors: String?
    var pendingCommands: [WebViewCommand] = []
    
    func send(_ command: WebViewCommand) {
        pendingCommands.append(command)
    }
    
    func updateState(url: URL, progress: Double, fragment: String? = nil, sasayakiCues: String? = nil, highlights: String? = nil, sentenceAnchors: String? = nil) {
        self.chapterURL = url
        self.progress = progress
        self.fragment = fragment
        self.sasayakiCues = sasayakiCues
        self.highlights = highlights
        self.sentenceAnchors = sentenceAnchors
    }
    
    func updateProgress(_ progress: Double) {
        self.progress = progress
        self.fragment = nil
    }
    
    /// Follows a link inside the open chapter.
    func jump(to fragment: String) {
        self.fragment = fragment
        send(.jumpToFragment(fragment))
    }
    
    func updateHighlights(_ highlights: String?) {
        self.highlights = highlights
    }
}

final class HoshiWKWebView: WKWebView {
    var onHighlightCreated: ((HighlightColor, HighlightData) -> Void)?
    var hasSelection: Bool = false
    
    /// Only the paginated reader installs this handler. Leave the continuous reader's
    /// WebKit commands, text selection and any focused form controls alone.
    var onPageArrow: ((String) -> Void)?
    var editingBook = false

    override var canBecomeFirstResponder: Bool { onPageArrow != nil || super.canBecomeFirstResponder }

    private var acceptsPageKeys: Bool {
        guard onPageArrow != nil, !hasSelection, !editingBook, alpha > 0, !isHidden,
              let window, window.isKeyWindow else { return false }
        // SwiftUI's native Menu has no sheet binding. Its button stays held until it closes.
        func hasMenuOrEditor(_ view: UIView) -> Bool {
            if (view as? UIButton)?.isHeld == true { return true }
            if view.isFirstResponder && (view is UITextField || view is UITextView) { return true }
            return view.subviews.contains(where: hasMenuOrEditor)
        }
        return !hasMenuOrEditor(window)
    }

    func requestPageFocus() {
        // Reacquire the responder chain only after loading a chapter or dismissing a
        // presentation. Ordinary layout updates must not keep taking focus away.
        Task { @MainActor [weak self] in
            guard let self, !isFirstResponder, acceptsPageKeys else { return }
            becomeFirstResponder()
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        guard acceptsPageKeys else { return super.keyCommands }
        let arrows = [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow].map { input in
            let key = UIKeyCommand(input: input, modifierFlags: [], action: #selector(pageArrow(_:)))
            key.wantsPriorityOverSystemBehavior = true
            key.allowsAutomaticMirroring = false
            return key
        }
        return arrows + (super.keyCommands ?? [])
    }

    @objc private func pageArrow(_ key: UIKeyCommand) {
        guard acceptsPageKeys, let input = key.input, key.modifierFlags.isEmpty else { return }
        onPageArrow?(input)
    }

    // https://stackoverflow.com/a/78488754
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard hasSelection else { return }
        let children = HighlightColor.allCases.map { color in
            let swatch = UIImage(systemName: "circle.fill")?.withTintColor(UIColor(color.swatch), renderingMode: .alwaysOriginal)
            return UIAction(title: color.rawValue.capitalized, image: swatch) { [weak self] _ in
                self?.createHighlight(color: color)
            }
        }
        let menu = UIMenu(
            title: "Highlight",
            image: UIImage(systemName: "highlighter"),
            options: [.displayAsPalette],
            preferredElementSize: .medium,
            children: children
        )
        builder.remove(menu: .learn)
        builder.insertSibling(menu, beforeMenu: .standardEdit)
    }
    
    private func createHighlight(color: HighlightColor) {
        let id = UUID()
        let script = "window.hoshiHighlights.createHighlight('\(color.rawValue)', '\(id.uuidString)')"
        evaluateJavaScript(script) { [weak self] result, _ in
            guard let body = result as? [String: Any],
                  let start = body["start"] as? Int,
                  let offset = body["offset"] as? Int,
                  let text = body["text"] as? String else {
                return
            }
            self?.onHighlightCreated?(color, HighlightData(
                id: id,
                start: start,
                offset: offset,
                text: text
            ))
        }
    }
}

/// Fonts live outside a book. Serve only font-manager entries so a publication never needs
/// permission to read the rest of Application Support (tokens, dictionaries and other books).
final class ReaderFontHandler: NSObject, WKURLSchemeHandler {
    static func url(name: String, verticalWriting: Bool) -> URL? {
        var parts = URLComponents()
        parts.scheme = "hoshi-font"
        parts.host = "font"
        parts.queryItems = [URLQueryItem(name: "name", value: name), URLQueryItem(name: "vertical", value: verticalWriting ? "1" : "0")]
        return parts.url
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let request = task.request.url,
              let parts = URLComponents(url: request, resolvingAgainstBaseURL: false),
              let name = parts.queryItems?.first(where: { $0.name == "name" })?.value,
              let font = try? FontManager.shared.fontUrl(name: name, verticalWriting: parts.queryItems?.first(where: { $0.name == "vertical" })?.value != "0"),
              let directory = try? BookStorage.getAppDirectory().appendingPathComponent("Fonts").standardizedFileURL.resolvingSymlinksInPath(),
              font.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(directory.path + "/"),
              let data = try? Data(contentsOf: font, options: .mappedIfSafe) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(url: request, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "font/otf", "Access-Control-Allow-Origin": "*"])!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

struct ReaderWebView: UIViewRepresentable {
    let userConfig: UserConfig
    let viewSize: CGSize
    let bridge: WebViewBridge
    let readAccessRoot: URL
    let textColor: String?
    let sasayakiTextColor: Color
    let sasayakiBackgroundColor: Color
    var onNextChapter: () -> Bool
    var onPreviousChapter: () -> Bool
    var onSaveBookmark: (Double) -> Void
    var onInternalLink: (URL) -> Bool
    var onInternalJump: (Double) -> Void
    var onTextSelected: ((SelectionData) async -> Int?)
    var onTapOutside: (() -> Void)
    var onPageTurn: (() -> Void)
    var onRestoreCompleted: (() -> Void)
    var onHighlightCreated: (HighlightColor, HighlightData) -> Void
    /// A pre-translated sentence's button was pressed; the payload is its `c{spine}s{start}` id.
    var onSentenceTranslate: (String) -> Void = { _ in }
    /// A picture in the chapter was tapped; the payload is its file.
    var onImageTapped: (URL) -> Void = { _ in }
    var allowsKeyboardPaging = true
    let maxSelectionLength: Int = 16
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(ReaderFontHandler(), forURLScheme: "hoshi-font")
        config.userContentController.add(context.coordinator, name: "textSelected")
        config.userContentController.add(context.coordinator, name: "restoreCompleted")
        config.userContentController.add(context.coordinator, name: "openAgain")
        config.userContentController.add(context.coordinator, name: "selectionState")
        config.userContentController.add(context.coordinator, name: "readerInputFocus")
        config.userContentController.add(context.coordinator, name: "sentenceTranslate")
        config.userContentController.add(context.coordinator, name: "imageTapped")
        config.defaultWebpagePreferences.preferredContentMode = .mobile

        let webView = HoshiWKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.navigationDelegate = context.coordinator
        
        let coordinator = context.coordinator
        webView.onHighlightCreated = { [weak coordinator] color, creation in
            coordinator?.parent.onHighlightCreated(color, creation)
        }
        
        let swipeLeft = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSwipeLeft(_:)))
        swipeLeft.direction = .left
        swipeLeft.delegate = context.coordinator
        swipeLeft.cancelsTouchesInView = false
        swipeLeft.delaysTouchesEnded = false
        webView.addGestureRecognizer(swipeLeft)
        
        let swipeRight = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSwipeRight(_:)))
        swipeRight.direction = .right
        swipeRight.delegate = context.coordinator
        swipeRight.cancelsTouchesInView = false
        swipeRight.delaysTouchesEnded = false
        webView.addGestureRecognizer(swipeRight)
        
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.delegate = context.coordinator
        tap.require(toFail: swipeLeft)
        tap.require(toFail: swipeRight)
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        webView.addGestureRecognizer(tap)
        
        context.coordinator.webView = webView
        
        webView.alpha = 0
        
        WebViewPreloader.shared.close()
        
        return webView
    }
    
    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if let page = webView as? HoshiWKWebView {
            if allowsKeyboardPaging && !userConfig.continuousMode {
                if page.onPageArrow == nil {
                    page.onPageArrow = { [weak coordinator = context.coordinator] input in
                        coordinator?.handlePageArrow(input)
                    }
                    page.requestPageFocus()
                }
            } else {
                page.onPageArrow = nil
            }
        }
        
        if !bridge.pendingCommands.isEmpty {
            let commands = bridge.pendingCommands
            bridge.pendingCommands.removeAll()
            for command in commands {
                switch command {
                case .loadChapter(let url, let progress, let fragment, let sasayakiCues, let highlights, let sentenceAnchors):
                    context.coordinator.currentURL = url
                    context.coordinator.pendingProgress = progress
                    context.coordinator.pendingFragment = fragment
                    context.coordinator.pendingSasayakiCues = sasayakiCues
                    context.coordinator.pendingHighlights = highlights
                    context.coordinator.pendingSentenceAnchors = sentenceAnchors
                    context.coordinator.cue = nil
                    context.coordinator.load(url, in: webView)
                case .restoreProgress(let progress):
                    guard context.coordinator.currentURL != nil else { continue }
                    context.coordinator.pendingProgress = progress
                    context.coordinator.pendingFragment = nil
                    context.coordinator.shouldSyncProgressAfterRestore = false
                    context.coordinator.readerGoesElsewhere()
                    webView.evaluateJavaScript("window.hoshiReader.restoreProgress(\(progress))") { _, _ in }
                case .jumpToFragment(let fragment):
                    guard context.coordinator.currentURL != nil else { continue }
                    context.coordinator.jumpToFragment(fragment)
                case .clearSelection:
                    guard context.coordinator.currentURL != nil else { continue }
                    context.coordinator.clearSelection()
                case .updateTextColor(let hex):
                    guard context.coordinator.currentURL != nil else { continue }
                    if let hex {
                        webView.evaluateJavaScript("document.documentElement.style.setProperty('--hoshi-text-color', '\(hex)')") { _, _ in }
                    } else {
                        webView.evaluateJavaScript("document.documentElement.style.removeProperty('--hoshi-text-color')") { _, _ in }
                    }
                case .updateSasayakiColors(let textHex, let backgroundHex):
                    guard context.coordinator.currentURL != nil else { continue }
                    webView.evaluateJavaScript("""
                        document.documentElement.style.setProperty('--hoshi-sasayaki-text-color', '\(textHex)');
                        document.documentElement.style.setProperty('--hoshi-sasayaki-background-color', '\(backgroundHex)');
                    """) { _, _ in }
                case .applySasayakiCues(let cues, let completion):
                    guard context.coordinator.currentURL != nil else { completion?(); continue }
                    webView.evaluateJavaScript("window.hoshiReader.applySasayakiCues(\(cues))") { _, _ in completion?() }
                case .highlightSasayakiCue(let id, let reveal):
                    guard context.coordinator.currentURL != nil else { continue }
                    context.coordinator.show(cue: (id, reveal))
                case .clearSasayakiCue:
                    guard context.coordinator.currentURL != nil else { continue }
                    context.coordinator.cue = nil
                    webView.evaluateJavaScript("window.hoshiReader.clearSasayakiCue()") { _, _ in }
                case .removeHighlight(let id):
                    guard context.coordinator.currentURL != nil else { continue }
                    let literal = context.coordinator.javaScriptStringLiteral(id)
                    webView.evaluateJavaScript("window.hoshiHighlights.removeHighlight(\(literal))") { _, _ in }
                }
            }
        }
        
        if context.coordinator.currentURL == nil, let url = bridge.chapterURL {
            context.coordinator.currentURL = url
            context.coordinator.pendingProgress = bridge.progress
            context.coordinator.pendingFragment = bridge.fragment
            context.coordinator.pendingSasayakiCues = bridge.sasayakiCues
            context.coordinator.pendingHighlights = bridge.highlights
            context.coordinator.pendingSentenceAnchors = bridge.sentenceAnchors
            context.coordinator.load(url, in: webView)
        }
        context.coordinator.layOutAgain()
    }
    
    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.isDismantled = true
        (webView as? HoshiWKWebView)?.onPageArrow = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "readerInputFocus")
        coordinator.selectionTask?.cancel()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.scrollView.delegate = nil
        coordinator.webView = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "textSelected")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "restoreCompleted")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "openAgain")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "selectionState")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "sentenceTranslate")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "imageTapped")
    }
    
    class Coordinator: NSObject, WKNavigationDelegate, UIGestureRecognizerDelegate, WKScriptMessageHandler {
        var isDismantled = false
        var selectionTask: Task<Void, Never>?
        var parent: ReaderWebView
        weak var webView: WKWebView?
        var currentURL: URL?
        var pendingProgress: Double = 0
        var pendingFragment: String?
        var pendingSentenceAnchors: String?
        var pendingSasayakiCues: String?
        var pendingHighlights: String?
        var shouldSyncProgressAfterRestore = false
        var recovery = LostPageRecovery()
        /// Counts the times the page was loaded or given a new size. What the page answers about
        /// an earlier layout no longer describes what it shows.
        private(set) var layout = 0
        /// Counts how often the reader went to another place in the chapter.
        private var jumps = 0
        private var laidOutSize = CGSize.zero
        /// False while a chapter loads. It is then laid out for the size the page has by the end.
        private var hasDocument = false
        private var waitsForForeground = false
        private var fadesIn = true
        /// False while a chapter loads or is laid out again, until it stands at its place.
        private var isInPlace = false
        /// Its process ended too often for the page to be loaded again by itself.
        private var isLost = false
        /// The audiobook sentence the page has not answered for yet.
        var cue: (id: String, reveal: Bool)?
        var isInBackground: (WKWebView) -> Bool = { $0.window?.windowScene?.activationState == .background }
        
        init(_ parent: ReaderWebView) {
            self.parent = parent
            super.init()
            LostPageRecovery.observeBecomingVisible(self, selector: #selector(readerBecameVisible))
        }
        
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "sentenceTranslate" {
                if let body = message.body as? [String: Any],
                   let id = body["id"] as? String, !id.isEmpty {
                    parent.onSentenceTranslate(id)
                }
                return
            }
            if message.name == "readerInputFocus" {
                (message.webView as? HoshiWKWebView)?.editingBook = message.body as? Bool ?? false
                return
            }
            if message.name == "selectionState" {
                if let hasSelection = message.body as? Bool, let hv = message.webView as? HoshiWKWebView {
                    hv.hasSelection = hasSelection
                }
                return
            }
            if message.name == "imageTapped" {
                // Only a picture stored inside this book's directory can be opened/shared.
                if let src = message.body as? String, let url = URL(string: src), url.isFileURL {
                    let target = url.standardizedFileURL.resolvingSymlinksInPath()
                    let root = parent.readAccessRoot.standardizedFileURL.resolvingSymlinksInPath()
                    let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
                    if target.path.hasPrefix(rootPrefix) {
                        parent.onImageTapped(target)
                    }
                }
                return
            }
            if message.name == "openAgain" {
                // The book's style sheet lays its text out in other blocks at the new size.
                if message.body as? Int == layout, let webView = message.webView { openChapterAgain(webView) }
                return
            }
            if message.name == "restoreCompleted" {
                if let shown = message.body as? Int, shown != layout { return }
                if shouldSyncProgressAfterRestore {
                    shouldSyncProgressAfterRestore = false
                    syncLinkJumpProgress()
                }
                UIView.animate(withDuration: parent.userConfig.disablePageTurnAnimation || !fadesIn ? 0 : 0.25) {
                    message.webView?.alpha = 1
                }
                (message.webView as? HoshiWKWebView)?.requestPageFocus()
                parent.onRestoreCompleted()
                isInPlace = true
                if let cue { show(cue: cue) }
            }
            if message.name == "textSelected" {
                guard !isDismantled, isInPlace, currentURL == parent.bridge.chapterURL,
                      message.frameInfo.isMainFrame, message.webView === webView,
                      let body = message.body as? [String: Any],
                      let selectionID = body["selectionId"] as? Int,
                      let text = body["text"] as? String,
                      let sentence = body["sentence"] as? String,
                      let rectData = body["rect"] as? [String: Any],
                      let x = rectData["x"] as? CGFloat,
                      let y = rectData["y"] as? CGFloat,
                      let w = rectData["width"] as? CGFloat,
                      let h = rectData["height"] as? CGFloat else {
                    return
                }
                let rect = CGRect(x: x, y: y, width: w, height: h)
                let normalizedOffset = body["normalizedOffset"] as? Int
                let selectionData = SelectionData(text: text, sentence: sentence, rect: rect,
                                                  normalizedOffset: normalizedOffset,
                                                  precedingText: body["precedingText"] as? String ?? "")
                
                selectionTask?.cancel()
                let number = layout
                selectionTask = Task {
                    guard !Task.isCancelled, layout == number, currentURL == parent.bridge.chapterURL,
                          let count = await parent.onTextSelected(selectionData),
                          !Task.isCancelled, layout == number, currentURL == parent.bridge.chapterURL else { return }
                    highlightSelection(count: count, selectionID: selectionID)
                }
            }
        }
        
        @MainActor
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            guard navigationAction.navigationType == .linkActivated,
                  let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }

            if handleInternalLink(url: url) {
                decisionHandler(.cancel)
                return
            }
            
            decisionHandler(.allow)
        }
        
        private var selectionJs: String {
            guard let url = Bundle.main.url(forResource: "selection", withExtension: "js"),
                  let js = try? String(contentsOf: url, encoding: String.Encoding.utf8) else {
                return ""
            }
            return js
        }
        
        private var readerJs: String {
            guard let url = Bundle.main.url(forResource: "reader", withExtension: "js"),
                  let js = try? String(contentsOf: url, encoding: String.Encoding.utf8) else {
                return ""
            }
            return js
        }
        
        private var translationsJs: String {
            guard let url = Bundle.main.url(forResource: "translations", withExtension: "js"),
                  let js = try? String(contentsOf: url, encoding: String.Encoding.utf8) else {
                return ""
            }
            return js
        }

        private var highlightsJs: String {
            guard let url = Bundle.main.url(forResource: "highlights", withExtension: "js"),
                  let js = try? String(contentsOf: url, encoding: String.Encoding.utf8) else {
                return ""
            }
            return js
        }
        
        /// iOS can discard the page's process while the app is in the background, leaving a blank
        /// page that answers nothing. Load the chapter again at the reader's last saved place.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            let visible = LostPageRecovery.isVisible(webView), reload = recovery.shouldReload(visible: visible)
            DiagnosticsCollector.shared.pageProcessEnded("EPUB", visible: visible, reloaded: reload)
            guard reload else {
                isLost = true
                laidOutSize = parent.viewSize
                return
            }
            openChapterAgain(webView)
        }
        
        @objc private func readerBecameVisible() {
            guard let webView, LostPageRecovery.isVisible(webView) else { return }
            if recovery.becameVisible() { openChapterAgain(webView) } else { layOutAgain() }
        }
        
        private func openChapterAgain(_ webView: WKWebView) {
            guard let url = currentURL else { return }
            pendingProgress = parent.bridge.progress
            pendingFragment = parent.bridge.fragment
            pendingSasayakiCues = parent.bridge.sasayakiCues
            pendingHighlights = parent.bridge.highlights
            pendingSentenceAnchors = parent.bridge.sentenceAnchors
            load(url, in: webView)
        }
        
        func load(_ url: URL, in webView: WKWebView) {
            selectionTask?.cancel()
            selectionTask = nil
            hasDocument = false
            (webView as? HoshiWKWebView)?.hasSelection = false
            (webView as? HoshiWKWebView)?.editingBook = false
            isLost = false
            recovery.loadedAgain()
            isInPlace = false
            waitsForForeground = false
            fadesIn = true
            layout += 1
            webView.alpha = 0
            webView.loadFileURL(url, allowingReadAccessTo: parent.readAccessRoot)
        }
        
        /// A fold, a rotation or a Split View divider gave the page a new size. The open chapter
        /// is laid out again and shows its place; loading it again took about a second.
        func layOutAgain() {
            let size = parent.viewSize
            guard let webView, hasDocument || isLost, size.width > 0, size.height > 0,
                  waitsForForeground || size != laidOutSize else { return }
            // iPadOS turns an app in the background to take pictures of it. The page answers when
            // it is back in front, and a hidden one would leave those pictures blank.
            waitsForForeground = isInBackground(webView)
            guard !waitsForForeground else { return }
            laidOutSize = size
            // There is no page left to lay out. A new size is a reason to try it once more.
            guard !isLost else { return openChapterAgain(webView) }
            isInPlace = false
            fadesIn = false
            layout += 1
            webView.alpha = 0
            let fragment = parent.bridge.fragment, number = layout
            shouldSyncProgressAfterRestore = fragment != nil
            let place = "{ fragment: \(fragment.map(javaScriptStringLiteral) ?? "null"), progress: \(parent.bridge.progress) }"
            let script = "window.hoshiReader ? (window.hoshiReader.resize(\(number), \(Int(size.width)), \(Int(size.height)), \(place)), true) : false"
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                // A document shown as it is has no text to lay out.
                guard let self, !self.isDismantled, self.layout == number, result as? Bool == false else { return }
                self.isInPlace = true
                webView.alpha = 1
            }
        }
        
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let bottomOverlap = parent.userConfig.verticalWriting ? parent.userConfig.fontSize : 0
            hasDocument = true
            laidOutSize = parent.viewSize
            let pageHeight = Int(parent.viewSize.height)
            let pageWidth = Int(parent.viewSize.width)
            
            let verticalPadding = Double(parent.userConfig.verticalPadding)
            let horizontalPadding = Double(parent.userConfig.horizontalPadding)
            
            let writingMode = parent.userConfig.verticalWriting ? "vertical-rl" : "horizontal-tb"
            let columnGapUnit = parent.userConfig.verticalWriting ? "vh" : "vw"
            let columnGapValue = parent.userConfig.verticalWriting
            ? verticalPadding
            : horizontalPadding
            
            let columnGap = parent.userConfig.verticalWriting
            ? "calc(\(columnGapValue)\(columnGapUnit) + \(bottomOverlap)px)"
            : "\(columnGapValue)\(columnGapUnit)"
            
            let bottomPaddingCss = parent.userConfig.verticalWriting && bottomOverlap > 0
            ? "padding-bottom: calc(\(verticalPadding / 2)vh + \(bottomOverlap)px) !important;"
            : ""
            
            let imgWidth = "\(100 - horizontalPadding)vw"
            let imgHeight = parent.userConfig.verticalWriting
            ? "calc(\(100 - verticalPadding)vh - \(Double(bottomOverlap) * (100 - verticalPadding) / 100)px)"
            : "\(100 - verticalPadding)vh"
            
            let textColorCss = """
            @media (prefers-color-scheme: light) { :root { --hoshi-text-color: #000; } }
            @media (prefers-color-scheme: dark) { :root { --hoshi-text-color: #fff; } }
            html, body { color: var(--hoshi-text-color) !important; }
            """
            
            let textColorOverrideJs: String = {
                guard let hex = parent.textColor else { return "" }
                return "document.documentElement.style.setProperty('--hoshi-text-color', '\(hex)');"
            }()
            
            let fontFaceCss = ReaderTextStyle.fontFaceCSS(
                font: parent.userConfig.selectedFont, verticalWriting: parent.userConfig.verticalWriting
            )
            
            var pageBreakCss = ""
            if parent.userConfig.avoidPageBreak {
                pageBreakCss = """
                p {
                    break-inside: avoid !important;
                    -webkit-column-break-inside: avoid !important;
                }
                """
            }
            
            let typographyCss = ReaderTextStyle.typographyDeclarations(
                font: parent.userConfig.selectedFont, size: parent.userConfig.fontSize,
                lineHeight: parent.userConfig.layoutAdvanced ? parent.userConfig.lineHeight : nil,
                characterSpacing: parent.userConfig.layoutAdvanced ? parent.userConfig.characterSpacing : nil
            )
            let paragraphSpacingCss = ReaderTextStyle.paragraphSpacingCSS(
                parent.userConfig.layoutAdvanced ? parent.userConfig.paragraphSpacing : nil,
                verticalWriting: parent.userConfig.verticalWriting
            )
            
            var gridCss = ""
            if !parent.userConfig.justifyText {
                gridCss = """
                text-align: start !important;
                hanging-punctuation: allow-end !important;
                line-break: strict !important;
                """
            }
            
            let css = """
            \(fontFaceCss)
            \(ReaderTextStyle.wordLayoutCSS)
            :root {
                --hoshi-sasayaki-text-color: \(UIColor(parent.sasayakiTextColor).hexString);
                --hoshi-sasayaki-background-color: \(UIColor(parent.sasayakiBackgroundColor).hexString);
            }
            \(ReaderTextStyle.lineBoxCSS)
            html, body {
                overflow: hidden !important;
                height: var(--page-height, 100vh) !important;
                width: var(--page-width, 100vw) !important;
                margin: 0 !important;
                padding: 0 !important;
                writing-mode: \(writingMode) !important;
            }
            body {
                \(typographyCss)
                box-sizing: border-box !important;
                column-width: var(--page-width, 100vw) !important;
                column-gap: \(columnGap);
                padding: \(verticalPadding / 2)vh \(horizontalPadding / 2)vw !important;
                \(bottomPaddingCss)
                \(gridCss)
            }
            body * {
                column-count: auto !important;
                -webkit-column-count: auto !important;
            }
            img.block-img {
                max-width: \(imgWidth) !important;
                max-height: \(imgHeight) !important;
                width: auto !important;
                height: auto !important;
                display: block !important;
                margin: auto !important;
                break-inside: avoid !important;
                -webkit-column-break-inside: avoid !important;
                object-fit: contain !important;
            }
            svg {
                max-width: \(imgWidth) !important;
                max-height: \(imgHeight) !important;
                width: 100% !important;
                height: 100% !important;
                display: block !important;
                margin: auto !important;
                break-inside: avoid !important;
                -webkit-column-break-inside: avoid !important;
            }
            .blur-wrapper {
                display: table;
                margin: auto;
                line-height: 0;
                overflow: hidden;
            }
            img.block-img.blurred,
            svg.blurred {
                filter: blur(24px) !important;
                clip-path: inset(0);
            }
            ::highlight(hoshi-selection) {
                background-color: rgba(160, 160, 160, 0.4) !important;
                color: inherit;
            }
            a {
                color: rgba(66, 108, 245, 1) !important;
            }
            \(ReaderTextStyle.rubyCSS(hidden: parent.userConfig.readerHideFurigana))
            \(sentenceButtonCss)
            ::highlight(hoshi-sasayaki) {
                color: var(--hoshi-sasayaki-text-color) !important;
                background-color: var(--hoshi-sasayaki-background-color) !important;
            }
            ruby.hoshi-sasayaki-ruby-active, ruby.hoshi-sasayaki-ruby-active * {
                color: var(--hoshi-sasayaki-text-color) !important;
                background-color: var(--hoshi-sasayaki-background-color) !important;
            }
            .hoshi-sasayaki-cue.hoshi-sasayaki-active {
                color: var(--hoshi-sasayaki-text-color) !important;
                background-color: var(--hoshi-sasayaki-background-color) !important;
            }
            \(HighlightColor.css)
            \(pageBreakCss)
            \(paragraphSpacingCss)
            \(textColorCss)
            """
            
            let spacerJs: String = {
                if parent.userConfig.verticalWriting {
                    guard verticalPadding > 0 || bottomOverlap > 0 else { return "" }
                    return """
                    var spacer = document.createElement('div');
                    spacer.style.height = 'calc(\(verticalPadding / 2)vh + \(bottomOverlap)px)';
                    spacer.style.width = '100%';
                    spacer.style.display = 'block';
                    spacer.style.breakInside = 'avoid';
                    document.body.appendChild(spacer);
                    """
                } else {
                    guard horizontalPadding > 0 else { return "" }
                    return """
                    var spacer = document.createElement('div');
                    spacer.style.height = '100%';
                    spacer.style.width = '\(horizontalPadding / 2)vw';
                    spacer.style.display = 'block';
                    spacer.style.breakInside = 'avoid';
                    document.body.appendChild(spacer);
                    """
                }
            }()
            
            let sasayakiSetupScript: String = {
                if let cues = pendingSasayakiCues {
                    return """
                    window.hoshiReader.applySasayakiCues(\(cues));
                    """
                }
                return ""
            }()
            pendingSasayakiCues = nil
            
            let highlightsSetupScript: String = {
                if let highlights = pendingHighlights {
                    return "window.hoshiHighlights.applyHighlights(\(highlights));"
                }
                return ""
            }()
            pendingHighlights = nil
            
            // Runs after the cue and highlight wrapping above, both of which split text nodes and
            // rebuild the offset map. Placing buttons first would leave them at stale positions.
            let translationsSetupScript: String = {
                if let anchors = pendingSentenceAnchors {
                    return "window.hoshiTranslations.apply(\(anchors));"
                }
                return ""
            }()
            pendingSentenceAnchors = nil

            let initialPlace: String = {
                shouldSyncProgressAfterRestore = pendingFragment != nil
                return "{ fragment: \(pendingFragment.map(javaScriptStringLiteral) ?? "null"), progress: \(pendingProgress) }"
            }()
            pendingFragment = nil
            
            let script = """
            (function() {
                // A spine item that is not an HTML document, such as a bare SVG image, has no
                // head or body to prepare. It is shown as it is, without the reader's scripts,
                // and marked so that a swipe leaves it.
                if (!document.head || !document.body) {
                    window.hoshiPlainDocument = true;
                    window.webkit?.messageHandlers?.restoreCompleted?.postMessage(null);
                    return;
                }
                var viewport = document.querySelector('meta[name="viewport"]');
                if (viewport) { viewport.remove(); }
                
                var newViewport = document.createElement('meta');
                newViewport.name = 'viewport';
                newViewport.content = 'width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no';
                document.head.appendChild(newViewport);
                
                var style = document.createElement('style');
                style.textContent = \(javaScriptStringLiteral(css));
                document.head.appendChild(style);
                \(textColorOverrideJs)
                
                \(spacerJs)
                // Inputs inside a book share the WKWebView responder chain.
                function reportReaderInput() {
                    const el = document.activeElement;
                    window.webkit?.messageHandlers?.readerInputFocus?.postMessage(
                        !!el && (el.isContentEditable || el.matches('input,textarea,select,iframe')));
                }
                document.addEventListener('focusin', reportReaderInput);
                document.addEventListener('focusout', reportReaderInput);
                reportReaderInput();
                \(selectionJs)
                \(readerJs)
                \(ReaderTextStyle.textLayoutScript)
                \(highlightsJs)
                \(translationsJs)
                window.hoshiReader.layout = \(layout);
                window.hoshiReader.pendingPlace = \(initialPlace);
                window.hoshiReader.setPageSize(\(pageWidth), \(pageHeight));
                window.hoshiReader.registerCopyText();
                
                if (\(parent.userConfig.readerHideFurigana)) {
                    document.querySelectorAll('rt').forEach(rt => rt.remove());
                }
                
                // wrap text not in spans inside ruby elements in spans to fix highlighting
                document.querySelectorAll('ruby').forEach(ruby => {
                    ruby.childNodes.forEach(node => {
                        if (node.nodeType === Node.TEXT_NODE && node.textContent.trim()) {
                            const span = document.createElement('span');
                            span.textContent = node.textContent;
                            node.replaceWith(span);
                        }
                    });
                });
                
                function setupImage(element, src, wrap) {
                    var target = element;
                    if (\(parent.userConfig.blurImages)) {
                        element.classList.add('blurred');
                        if (wrap) {
                            target = document.createElement('div');
                            target.className = 'blur-wrapper';
                            element.before(target);
                            target.append(element);
                        }
                    }
                    target.onclick = event => {
                        event.preventDefault();
                        event.stopPropagation();
                        if (element.classList.contains('blurred')) {
                            element.classList.remove('blurred');
                            return;
                        }
                        webkit.messageHandlers.imageTapped.postMessage(new URL(src, document.baseURI).href);
                    };
                }
                
                document.querySelectorAll('svg').forEach(svg => {
                    var svgImage = svg.querySelector('image');
                    if (!svgImage) {
                        return;
                    }
                    setupImage(svg, svgImage.href.baseVal, false);
                });
                
                // apply style to big images only, some epubs have inline pictures as "text"
                var images = document.querySelectorAll('img');
                var imagePromises = Array.from(images).map(img => {
                    return new Promise(resolve => {
                        function processImg() {
                            var isGaiji = img.classList.contains('gaiji') || img.classList.contains('gaiji-line');
                            if (!isGaiji && (img.naturalWidth > 256 || img.naturalHeight > 256)) {
                                img.classList.add('block-img');
                                setupImage(img, img.src, true);
                            }
                            resolve();
                        }
                        // complete covers a failed load too: its error event fired before this ran.
                        if (img.complete) {
                            processImg();
                        } else {
                            img.onload = processImg;
                            img.onerror = () => resolve();
                            // A remote image that stalls must not keep the page from opening.
                            setTimeout(resolve, 10000);
                        }
                    });
                });
                
                if (document.fonts) imagePromises.push(document.fonts.ready);
                Promise.all(imagePromises).then(() => {
                    return new Promise(resolve => setTimeout(resolve, 50));
                }).then(async () => {
                    // The page can have been given another size while its chapter opened, or still
                    // be as wide as WebKit's default.
                    await window.hoshiReader.viewportSettled();
                    window.hoshiReader.isOpen = true;
                    try { window.hoshiTextLayout?.prepare(window.hoshiReader, true); }
                    catch (error) { console.error('hoshiTextLayout', error); }
                    window.hoshiReader.buildNodeOffsets();
                    \(highlightsSetupScript)
                    \(translationsSetupScript)
                    \(sasayakiSetupScript)
                    window.hoshiReader.showPendingPlace();
                });
            })();
            """
            
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        
        private func navigate(_ direction: NavigationDirection) {
            // A hidden page is one whose chapter is still being replaced: it has no turn to give.
            guard let webView = webView, webView.alpha > 0 else { return }
            
            clearSelection()
            parent.onPageTurn()
            
            let script = paginationScript(direction: direction)
            let chapter = currentURL, number = layout
            
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                // An earlier swipe can have turned the chapter this answer is about, or a fold
                // can have put the page back at its saved place.
                guard let self, !self.isDismantled, self.layout == number, self.parent.bridge.chapterURL == chapter else { return }
                
                switch result as? String {
                case "scrolled":
                    self.saveBookmark()
                case "limit":
                    let chapterChanged = direction == .forward ? self.parent.onNextChapter() : self.parent.onPreviousChapter()
                    if chapterChanged {
                        webView.alpha = 0
                    }
                default:
                    // No answer: the page's process is gone or the chapter is still loading.
                    // Turning the chapter here would save a place the reader never chose.
                    break
                }
            }
        }
        
        private func paginationScript(direction: NavigationDirection) -> String {
            let jsDirection = direction == .forward ? "forward" : "backward"
            return """
            (function() {
                // A document shown as it is has no pages of its own: every swipe leaves it. A
                // chapter that is still loading, or a page that cannot answer, gives no result.
                if (window.hoshiReader) return window.hoshiReader.paginate('\(jsDirection)');
                return window.hoshiPlainDocument ? 'limit' : null;
            })()
            """
        }
        
        func handlePageArrow(_ input: String) {
            guard !isDismantled, isInPlace, parent.allowsKeyboardPaging, !parent.userConfig.continuousMode else { return }
            // The arrow points at the incoming page, opposite to the finger's swipe.
            switch input {
            case UIKeyCommand.inputLeftArrow: navigate(parent.userConfig.verticalWriting ? .forward : .backward)
            case UIKeyCommand.inputRightArrow: navigate(parent.userConfig.verticalWriting ? .backward : .forward)
            default: break
            }
        }

        @objc func handleSwipeLeft(_ gesture: UISwipeGestureRecognizer) {
            navigate(parent.userConfig.verticalWriting ? .backward : .forward)
        }
        
        @objc func handleSwipeRight(_ gesture: UISwipeGestureRecognizer) {
            navigate(parent.userConfig.verticalWriting ? .forward : .backward)
        }
        
        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let webView = webView else {
                return
            }
            
            let point = gesture.location(in: webView)
            let maxLength = parent.maxSelectionLength
            
            let script = "window.hoshiSelection.selectText(\(point.x), \(point.y), \(maxLength))"
            
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                guard let self, !self.isDismantled else { return }
                if result is NSNull || result == nil {
                    self.parent.onTapOutside()
                }
            }
        }
        
        func saveBookmark() {
            fetchCurrentProgress { [weak self] progress in
                guard let self, !self.isDismantled else { return }
                self.parent.onSaveBookmark(progress)
            }
        }
        
        /// The place the reader chooses counts, not that of a sentence reached just before.
        func readerGoesElsewhere() {
            cue?.reveal = false
            jumps += 1
        }

        /// Marks the audiobook's sentence and goes to it if asked. A page still being laid out
        /// goes to its own place at the end, so the sentence waits for that.
        func show(cue: (id: String, reveal: Bool)) {
            self.cue = cue
            guard isInPlace, let webView else { return }
            let chapter = currentURL, number = layout, jump = jumps
            let script = "window.hoshiReader.highlightSasayakiCue(\(javaScriptStringLiteral(cue.id)), \(cue.reveal))"
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                // The chapter can turn before the answer comes, which is about the old one. A page
                // laid out again meanwhile shows the sentence again.
                guard let self, !self.isDismantled, self.layout == number, self.parent.bridge.chapterURL == chapter else { return }
                if self.cue?.id == cue.id { self.cue = nil }
                if let progress = result as? Double, self.jumps == jump {
                    self.parent.onPageTurn()
                    self.parent.onSaveBookmark(progress)
                }
            }
        }
        
        func jumpToFragment(_ fragment: String) {
            guard let webView = webView else {
                return
            }
            shouldSyncProgressAfterRestore = true
            readerGoesElsewhere()
            let script = "window.hoshiReader.jumpToFragment(\(javaScriptStringLiteral(fragment)))"
            webView.evaluateJavaScript(script) { _, _ in }
        }
        
        private func syncLinkJumpProgress() {
            fetchCurrentProgress { [weak self] progress in
                guard let self else { return }
                self.parent.onInternalJump(progress)
            }
        }
        
        private func fetchCurrentProgress(_ completion: @escaping (Double) -> Void) {
            guard let webView = webView else {
                return
            }
            
            // The chapter can turn while its page is measured. The answer is about the old one.
            let chapter = currentURL, number = layout
            webView.evaluateJavaScript("window.hoshiReader.calculateProgress()") { [weak self] result, _ in
                guard let progress = result as? Double,
                      let self, self.layout == number, self.parent.bridge.chapterURL == chapter else {
                    return
                }
                completion(progress)
            }
        }
        
        func javaScriptStringLiteral(_ value: String) -> String {
            let escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
            return "'\(escaped)'"
        }
        
        @discardableResult
        private func handleInternalLink(url: URL) -> Bool {
            if url.isFileURL {
                // Let WebKit open other local resources, but never navigate to a missing file.
                return parent.onInternalLink(url) || (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) != true
            }
            
            // Consume outbound links from book content while preserving EPUB navigation.
            return true
        }
        
        func highlightSelection(count: Int, selectionID: Int) {
            guard let webView = webView else {
                return
            }
            
            webView.evaluateJavaScript("window.hoshiSelection.highlightSelection(\(count), \(selectionID))") { _, _ in }
        }
        
        func clearSelection() {
            selectionTask?.cancel()
            guard let webView = webView else {
                return
            }
            webView.evaluateJavaScript("window.hoshiSelection.clearSelection()") { _, _ in }
        }
        
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if otherGestureRecognizer is UILongPressGestureRecognizer {
                return false
            }
            return true
        }
    }
}
