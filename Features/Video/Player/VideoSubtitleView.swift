//
//  VideoSubtitleView.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import WebKit
import ViewerCore

/// A tapped word, where it sits in the player, and how to mark the part a dictionary matched:
/// `highlight` takes the UTF-16 offset in the cue at which the match ends.
struct SubtitleWordSelection {
    let tap: VideoSubtitleTap
    var rect: CGRect
    /// The whole line the word is in, readings included, in the same space as `rect`.
    var line = CGRect.zero
    let highlight: @MainActor (Int) async -> Bool
}

/// The scroll viewport reserves space for one translation button. Only the measured text boxes
/// determine where it sits. Changing their width never changes the WebKit wrapping width.
nonisolated struct VideoCaptionLayout {
    static let buttonSize: CGFloat = 44
    static let gap: CGFloat = 8
    static let reserve = buttonSize + gap

    let viewportWidth: CGFloat
    let captionOffset: CGFloat
    let buttonOffset: CGFloat

    init(width: CGFloat, boxes: [CGRect], translated: Bool) {
        let width = max(0, width)
        let reserve = translated ? Self.reserve : 0
        viewportWidth = max(0, width - reserve)
        let widest = min(viewportWidth, boxes.map(\.width).max() ?? viewportWidth)
        // Center the Japanese on the picture unless the button would run off-screen.
        captionOffset = min(0, (width - widest) / 2 - reserve)
        buttonOffset = captionOffset + widest / 2 + Self.gap + Self.buttonSize / 2
    }

    /// A scrolled WebKit line can extend beyond both edges of the player. Protect the visible
    /// viewport while preserving the selected glyph's horizontal position.
    static func lookupAnchor(word: CGRect, line: CGRect, viewport: CGRect) -> CGRect {
        let protected = viewport.isEmpty ? line : viewport
        guard !protected.isEmpty else { return word }
        return CGRect(x: word.minX, y: protected.minY, width: word.width, height: protected.height)
    }
}

/// Frames of the parts of a subtitle row that own taps: the individual text boxes. The
/// row itself spans the whole picture width, so the player uses these to treat taps beside them as
/// taps on the picture. They are measured in the panel's own coordinate space, which the player
/// names on the subtitle panel: a frame taken in an outer space went stale when the panel grew
/// and moved for a taller cue, while a position inside the panel does not depend on where it sits.
nonisolated struct SubtitleHitRegionsKey: PreferenceKey {
    static let coordinateSpace = "subtitle-panel"
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

/// A subtitle line whose translucent box hugs the rendered text. The web view keeps the full row
/// width so line wrapping never depends on the box. The player shares one control across cues.
struct TappableSubtitle: View {
    let text: String
    let fontSize: Double
    var showFurigana = true
    var readings: [SubtitleReading] = []
    /// Evaluated lazily only when the subtitle text or appearance actually changes.
    var tokens: (() -> [RubyToken])? = nil
    var scanLength = 32
    var isLookupActive = false
    var isSelectedCue = false
    var boxOpacity = 0.58
    var onBackgroundTap: () -> Void = {}
    var onTap: (SubtitleWordSelection) -> Void
    @State private var size = CGSize(width: 0, height: 70)
    @State private var frame: CGRect = .zero
    @State private var boxFrame: CGRect = .zero
    static let horizontalMargin: CGFloat = 12
    private let verticalMargin: CGFloat = 4
    var body: some View {
        let boxWidth = size.width > 0 ? size.width + 2 * Self.horizontalMargin : nil
        SubtitleWebContent(text: text, fontSize: fontSize, showFurigana: showFurigana, readings: readings, tokens: tokens, scanLength: scanLength, isLookupActive: isLookupActive, isSelectedCue: isSelectedCue, size: $size, onBackgroundTap: onBackgroundTap) { selection in
            var positioned = selection
            positioned.rect = selection.rect.offsetBy(dx: frame.minX, dy: frame.minY)
            positioned.line = frame
            onTap(positioned)
        }
            .frame(height: size.height)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("current-subtitle")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("player")) } action: { frame = $0 }
            .padding(.vertical, verticalMargin)
            // Nothing is drawn until the text has been measured: an unconstrained frame would flash a full-row band.
            .background {
                if let boxWidth {
                    RoundedRectangle(cornerRadius: 12).fill(.black.opacity(boxOpacity)).frame(maxWidth: boxWidth)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(SubtitleHitRegionsKey.coordinateSpace)) } action: { boxFrame = $0 }
                }
            }
            // An empty box tells the player WebKit has yet to measure this cue.
            .preference(key: SubtitleHitRegionsKey.self, value: [boxFrame])
    }
}

/// Caption HTML never has editable controls. Its WebKit responder can still
/// claim text input when a word is tapped, even with text selection disabled.
final class VideoCaptionWebView: WKWebView {}

private struct SubtitleWebContent: UIViewRepresentable {
    let text: String
    let fontSize: Double
    let showFurigana: Bool
    let readings: [SubtitleReading]
    let tokens: (() -> [RubyToken])?
    let scanLength: Int
    let isLookupActive: Bool
    let isSelectedCue: Bool
    @Binding var size: CGSize
    var onBackgroundTap: () -> Void
    var onTap: (SubtitleWordSelection) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Subtitle size belongs to Subtitle Settings. Keep fast taps and pinches
        // from magnifying this embedded text surface independently of the picture.
        config.ignoresViewportScaleLimits = false
        config.userContentController.add(context.coordinator, name: "lookup")
        config.userContentController.add(context.coordinator, name: "size")
        config.userContentController.add(context.coordinator, name: "backgroundTap")
        let view = VideoCaptionWebView(frame: .zero, configuration: config)
        view.isOpaque = false; view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.scrollView.pinchGestureRecognizer?.isEnabled = false
        view.navigationDelegate = context.coordinator
        context.coordinator.webView = view
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
        let signature = "\(text)|\(fontSize)|\(showFurigana)|\(readings)"
        // Clear the highlight once when the popup closes, not on every 100 ms clock update.
        if context.coordinator.selectedCue != isSelectedCue {
            context.coordinator.selectedCue = isSelectedCue
            if !isSelectedCue {
                context.coordinator.activeTap = nil
                view.evaluateJavaScript("window.clearSubtitleSelection?.(\(context.coordinator.lastRequest))")
            }
        }
        guard context.coordinator.signature != signature else { return }
        context.coordinator.activeTap = nil
        context.coordinator.signature = signature
        let resolvedTokens = tokens?() ?? Furigana.tokens(text, readings: readings)
        let content = captionHTML(resolvedTokens)
        context.coordinator.load("""
        <head><meta name="viewport" content="width=device-width,initial-scale=1,minimum-scale=1,maximum-scale=1,user-scalable=no"><style>
        *{box-sizing:border-box}html,body{padding:0;margin:0;background:transparent;color:white;overflow:hidden;touch-action:manipulation}
        #subtitle{
            position:relative;isolation:isolate;
            font-family:-apple-system,'Hiragino Sans',sans-serif;font-size:\(fontSize)px;
            text-align:center;text-shadow:0 1px 3px black;line-height:1.25;
            white-space:pre-wrap;text-wrap:balance;line-break:strict;overflow-wrap:anywhere;
            padding:3px 0 4px;width:fit-content;max-width:calc(100% - \(2 * TappableSubtitle.horizontalMargin)px);
            margin:0 auto;-webkit-text-size-adjust:100%;user-select:none;-webkit-user-select:none
        }
        #subtitle.measure{white-space:pre;width:max-content;max-width:none}
        /* Balance around complete words. WebKit overcounts inline ruby when balancing
           bare character spans. Let only the rows with readings grow to accommodate them. */
        :is(.word,[data-offset]):not(:has([data-skip])){display:inline-block;max-width:100%}
        ruby{ruby-position:over}rt{font-size:max(8px,0.4em);line-height:1;font-weight:400;color:#c5cad5;user-select:none}
        span{cursor:pointer}.selected{color:#efba6b}
        #word-highlight{position:absolute;inset:0;pointer-events:none;z-index:-1}
        #word-highlight span{position:absolute;background:rgba(239,186,107,.16);border-radius:3px}
        </style></head><body><div id="subtitle" class="measure">\(content)<span id="word-highlight" aria-hidden="true"></span></div><script>
        const root=document.getElementById('subtitle');
        const marks=document.getElementById('word-highlight');
        \(wordHighlightScript)
        function paintSubtitleSelection(){
            paintWordRuns(marks, root, root.querySelectorAll('[data-char].selected'), false);
        }
        // Scope the shared tap script's bridge to this document. A late
        // message from a previous page must not act on the replacement cue.
        function subtitleHandler(name) {
            return {postMessage: body => window.webkit.messageHandlers[name].postMessage(
                {...body, documentID: document.documentElement.dataset.subtitleId}
            )};
        }
        {
            const webkit = {messageHandlers: {
                lookup: subtitleHandler('lookup'), backgroundTap: subtitleHandler('backgroundTap')
            }};
            \(Furigana.subtitleTapScript)
            // Preserve read access to the shared script's current request.
            Object.defineProperty(window, 'selectionRequest', {get: () => selectionRequest});
        }
        // Preserve explicit speaker breaks and the original UTF-16 tap targets. Fit a
        // near miss only if the longest authored line can fit with a small adjustment.
        const naturalWidth=root.getBoundingClientRect().width;
        root.classList.remove('measure');
        const requested=\(fontSize);
        let previousWidth;
        function fitCaption(){
            const width=document.documentElement.clientWidth;
            if(width === previousWidth) return;
            previousWidth=width;
            const available=width - \(2 * TappableSubtitle.horizontalMargin);
            const minimum=Math.max(18, requested * 0.875);
            let fitted=naturalWidth > available ? requested * (available - 1) / naturalWidth : requested;
            // At phone widths an authored line may miss by just a few points.
            // Reclaim padding before breaking a word or shrinking below the size floor.
            const compact=width < 360 && fitted < minimum && requested * (width - 9) / naturalWidth >= minimum;
            root.style.maxWidth='';
            if (compact) fitted=Math.min(requested, requested * (width - 9) / naturalWidth);
            root.style.fontSize=fitted < requested && fitted >= minimum ? fitted+'px' : '';
            if (compact) {
                // Ruby stops shrinking at 8px, so scaling the measured width alone can
                // leave a third row. Confirm the result at the actual fitted font size.
                root.classList.add('measure');
                const actual=root.getBoundingClientRect().width;
                if (actual > width - 8) {
                    root.style.fontSize=Math.max(minimum, fitted * (width - 9) / actual)+'px';
                }
                const fits=root.getBoundingClientRect().width <= width - 8;
                root.classList.remove('measure');
                if (fits) root.style.maxWidth='calc(100% - 8px)';
                else root.style.fontSize='';
            }
        }
        fitCaption();
        new ResizeObserver(fitCaption).observe(document.documentElement);
        const report=()=>{
            if(marks.firstChild) paintSubtitleSelection();
            const r=root.getBoundingClientRect();
            subtitleHandler('size').postMessage({width:Math.ceil(r.width),height:Math.ceil(r.height)});
        };
        new ResizeObserver(report).observe(root);report();
        </script></body></html>
        """)
    }

    /// Supplied ruby can stop at the kanji of a verb. Ask the same tokenizer for
    /// boundaries on the visible text so the kana ending wraps with that kanji.
    /// Keep each original tap target, including its offset past any inline readings.
    private func captionHTML(_ tokens: [RubyToken]) -> String {
        func render(_ tokens: [RubyToken]) -> String {
            Furigana.html(tokens, showReadings: showFurigana, interactive: true) {
                !JapaneseTap.scan($0, limit: 1).isEmpty
            }
        }
        guard tokens.contains(where: { !$0.isAutomaticReading && $0.reading != nil }) else {
            return render(tokens)
        }
        let visible = tokens.map(\.surface).joined()
        let starts = Set(Furigana.tokens(visible).map(\.offset))
        var offset = 0, start = 0
        var html = ""
        for (index, token) in tokens.enumerated() {
            offset += token.surface.utf16.count
            let end = index + 1
            guard end == tokens.count || starts.contains(offset) else { continue }
            let part = render(Array(tokens[start..<end]))
            html += end - start == 1 ? part : "<span class=\"word\">\(part)</span>"
            start = end
        }
        return html
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.activeTap = nil
        coordinator.webView = nil
        view.navigationDelegate = nil
        view.configuration.userContentController.removeAllScriptMessageHandlers()
    }
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: SubtitleWebContent
        var signature = ""
        var selectedCue = false
        // The page's request counter starts over after a WebKit process loss.
        // Track a tap outside the page so two first taps can never share a reply.
        struct ActiveTap {
            let id = UUID()
            let offset: Int
            var end: Int?
        }
        var activeTap: ActiveTap?
        var lastRequest = 0
        weak var webView: WKWebView?
        private var documentID = UUID().uuidString
        private var navigation: WKNavigation?
        private var html = ""
        private let recovery = LostPageRecovery()
        init(parent: SubtitleWebContent) {
            self.parent = parent
            super.init()
            LostPageRecovery.observeBecomingVisible(self, selector: #selector(subtitleBecameVisible))
        }
        func load(_ html: String) {
            self.html = html
            lastRequest = 0
            recovery.loadedAgain()
            documentID = UUID().uuidString
            let header = "<!doctype html><html lang=\"ja\" data-subtitle-id=\"\(documentID)\">"
            navigation = webView?.loadHTMLString(header + html, baseURL: nil)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // A paused lookup can outlive the caption process during an Anki handoff.
            // Request zero only paints on a fresh document, before its first new tap.
            guard webView === self.webView, let navigation, navigation === self.navigation,
                  selectedCue, lastRequest == 0, let tap = activeTap, let end = tap.end else { return }
            webView.evaluateJavaScript("window.highlightMatchedWord?.(0, \(tap.offset), \(end))")
        }
        /// iOS can end the page's process while the video is paused. The line would stay blank until
        /// the next one, and WebKit's own reload cannot bring back a page made from a string.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard webView === self.webView else { return }
            documentID = UUID().uuidString
            navigation = nil
            let visible = LostPageRecovery.isVisible(webView), reload = recovery.shouldReload(visible: visible)
            DiagnosticsCollector.shared.pageProcessEnded("Video subtitle", visible: visible, reloaded: reload)
            if reload { load(html) }
        }
        @objc private func subtitleBecameVisible() {
            guard let webView, LostPageRecovery.isVisible(webView), recovery.becameVisible() else { return }
            load(html)
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let webView, message.webView === webView,
                  let body = message.body as? [String: Any], body["documentID"] as? String == documentID else { return }
            if message.name == "backgroundTap" {
                if parent.isLookupActive { parent.onBackgroundTap() }
            } else if message.name == "size", let width = body["width"] as? Double, let height = body["height"] as? Double, width.isFinite, height.isFinite {
                let size = CGSize(width: max(0, min(10000, width)), height: max(36, min(10000, height)))
                if abs(parent.size.width - size.width) > 1 || abs(parent.size.height - size.height) > 1 { parent.size = size }
            } else if message.name == "lookup", let request = body["request"] as? Int, request > lastRequest, let offset = body["offset"] as? Int,
                      let x = body["x"] as? Double, let y = body["y"] as? Double, let width = body["width"] as? Double, let height = body["height"] as? Double, [x, y, width, height].allSatisfy(\.isFinite) {
                guard let tap = VideoSubtitleTap(text: parent.text, offset: offset, scanLength: parent.scanLength) else { return }
                lastRequest = request
                let selection = ActiveTap(offset: offset)
                activeTap = selection
                parent.onTap(SubtitleWordSelection(tap: tap, rect: CGRect(x: x, y: y, width: width, height: height),
                                                   highlight: { [weak self] end in
                    guard let self, !Task.isCancelled, self.activeTap?.id == selection.id, let webView = self.webView else { return false }
                    self.activeTap?.end = end
                    let document = self.documentID
                    let marked = try? await webView.callAsyncJavaScript("""
                        return document.documentElement.dataset.subtitleId === expectedID &&
                            window.highlightMatchedWord(request, offset, end);
                        """, arguments: ["expectedID": document, "request": self.lastRequest, "offset": offset, "end": end],
                        in: nil, contentWorld: .page) as? Bool
                    return marked == true && !Task.isCancelled && self.activeTap?.id == selection.id && self.documentID == document
                }))
            }
        }
    }
}
