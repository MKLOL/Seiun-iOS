import SwiftUI
import WebKit

/// A single scrolling document uses the EPUB reader's font service, CSS, ruby and selection engine.
struct PodcastTranscriptWebView: UIViewRepresentable {
    let transcript: PodcastTranscript
    let config: UserConfig
    let current: Int?
    let showEnglish: Bool
    let following: Bool
    let selectionRevision: Int
    var onPlay: (Int) -> Void
    var onWordTap: (Int, Int?) -> Void
    var onSelect: (Int, SelectionData) async -> Int?
    var onScroll: () -> Void
    var onTapOutside: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(ReaderFontHandler(), forURLScheme: "hoshi-font")
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        for name in Coordinator.messages {
            configuration.userContentController.add(context.coordinator, name: name)
        }
        for name in ["selection", "furigana", "podcast-transcript"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "js"),
               let source = try? String(contentsOf: url, encoding: .utf8) {
                configuration.userContentController.addUserScript(WKUserScript(
                    source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
            }
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.delegate = context.coordinator
        webView.navigationDelegate = context.coordinator
        webView.accessibilityIdentifier = "podcast-transcript-lines"
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.delegate = context.coordinator
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        webView.addGestureRecognizer(tap)
        context.coordinator.webView = webView
        webView.loadHTMLString(Self.skeleton, baseURL: nil)
        return webView
    }

    fileprivate static let skeleton = """
        <!doctype html><html lang="ja"><head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
        <style id="reader-style"></style>
        </head><body><main id="transcript"></main></body></html>
        """

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.update()
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.cancel()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.scrollView.delegate = nil
        for name in Coordinator.messages { webView.configuration.userContentController.removeScriptMessageHandler(forName: name) }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        static let messages = ["textSelected", "podcastPlay", "podcastOutside", "podcastAnchor"]
        var parent: PodcastTranscriptWebView
        weak var webView: WKWebView?
        private var ready = false
        private var document: PodcastTranscript?
        // Only a line ID and its viewport offset survive loss of the WebContent process.
        private(set) var readingAnchor: [String: Any]?
        private var needsDocument = false
        private var style = ""
        private var revision = 0
        private var selectionTask: Task<Void, Never>?
        private var readingTask: Task<Void, Never>?
        private var epoch = 0
        private var selectionEpoch = 0
        private var stateSignature = ""

        private let recovery = LostPageRecovery()

        init(_ parent: PodcastTranscriptWebView) {
            self.parent = parent
            super.init()
            LostPageRecovery.observeBecomingVisible(self, selector: #selector(transcriptBecameVisible))
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            update()
        }

        /// iOS can discard the page's process during long background listening. The page came
        /// from a string, so WebKit's own reload would leave a blank `about:blank`; load the
        /// skeleton again and let `update()` resend the document, style and playback state.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            cancel()
            parent.onTapOutside()
            ready = false; needsDocument = true; style = ""; styleInputs = nil; stateSignature = ""
            let visible = LostPageRecovery.isVisible(webView), reload = recovery.shouldReload(visible: visible)
            DiagnosticsCollector.shared.pageProcessEnded("Podcast transcript", visible: visible, reloaded: reload)
            guard reload else { return }
            webView.loadHTMLString(PodcastTranscriptWebView.skeleton, baseURL: nil)
        }

        @objc private func transcriptBecameVisible() {
            guard let webView, LostPageRecovery.isVisible(webView), recovery.becameVisible() else { return }
            webView.loadHTMLString(PodcastTranscriptWebView.skeleton, baseURL: nil)
        }

        func update() {
            guard ready, let webView else { return }
            // The style comes before the text. A change of style keeps the reader's place, and on a
            // new page that took the margins for a place and opened it scrolled down.
            // Playback redraws this view five times a second. Build the stylesheet, which checks
            // the font file on disk, only when one of its inputs changed.
            let inputs = StyleInputs(config: parent.config, colorScheme: parent.colorScheme)
            let css = inputs == styleInputs && !awaitingFontFile ? style : stylesheet(inputs)
            styleInputs = inputs
            if style != css {
                style = css
                clearSelection()
                webView.callAsyncJavaScript("""
                    const revision = ++window.hoshiTranscript.layoutRevision;
                    const anchor = window.hoshiTranscript.visibleAnchor();
                    document.getElementById('reader-style').textContent = css;
                    await document.fonts.ready;
                    const transcript = window.hoshiTranscript;
                    if (revision === transcript.layoutRevision) {
                        if (transcript.state.following && transcript.state.current != null) transcript.revealCurrent();
                        else transcript.restoreAnchor(anchor);
                    }
                    """, arguments: ["css": css], in: nil, in: .page) { _ in }
            }
            if parent.following || document != parent.transcript { readingAnchor = nil }
            if needsDocument || document != parent.transcript {
                cancel()
                needsDocument = false
                document = parent.transcript
                stateSignature = ""
                let lines: [[String: Any]] = parent.transcript.lines.map { line in
                    let time = StatisticsMath.duration(line.start)
                    return ["text": line.text, "english": line.english ?? "", "time": time,
                            "playLabel": String(localized: "Play from \(time)")]
                }
                webView.callAsyncJavaScript("window.hoshiTranscript.setDocument(lines, anchor)",
                    arguments: ["lines": lines, "anchor": readingAnchor.map { $0 as Any } ?? NSNull()],
                    in: nil, in: .page) { _ in }
                let transcriptLines = parent.transcript.lines
                let documentEpoch = epoch
                readingTask = Task { [weak self] in
                    let work = Task.detached(priority: .userInitiated) {
                        try transcriptLines.map { try $0.rubyAnnotations() }
                    }
                    let result = try? await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: { work.cancel() }
                    guard let self, !Task.isCancelled, documentEpoch == self.epoch, let result else { return }
                    let readings = result.map { $0.map { ["start": $0.start, "length": $0.length, "reading": $0.reading] as [String: Any] } }
                    // The page defers text replacement while a lookup owns a DOM range.
                    self.webView?.callAsyncJavaScript("window.hoshiTranscript.setReadings(readings)", arguments: ["readings": readings], in: nil, in: .page) { _ in }
                }
            }
            if revision != parent.selectionRevision {
                revision = parent.selectionRevision
                clearSelection()
            }
            let signature = "\(parent.current ?? -1)|\(parent.following)|\(parent.showEnglish)"
            if stateSignature != signature {
                stateSignature = signature
                sendState(signature)
            }
        }

        private func sendState(_ signature: String, retrying: Bool = false) {
            let documentEpoch = epoch
            let state: [String: Any] = ["current": parent.current.map { $0 as Any } ?? NSNull(),
                "following": parent.following, "showEnglish": parent.showEnglish]
            webView?.callAsyncJavaScript("window.hoshiTranscript.update(state, force); return true",
                arguments: ["state": state, "force": retrying], in: nil, in: .page) { [weak self] result in
                // A transient failure must not leave a paused or long line unmarked. Retry once
                // while the same page and playback state are current, then allow a later refresh.
                guard case .failure = result, let self, self.epoch == documentEpoch,
                      self.stateSignature == signature else { return }
                if retrying { self.stateSignature = "" }
                else { self.sendState(signature, retrying: true) }
            }
        }

        /// Everything the stylesheet is built from.
        private struct StyleInputs: Equatable {
            let font: String
            let size: Int
            let lineHeight: Double?
            let characterSpacing: Double?
            let hideFurigana: Bool
            let color: String
            let dark: Bool

            @MainActor init(config: UserConfig, colorScheme: ColorScheme) {
                font = config.selectedFont; size = config.fontSize
                lineHeight = config.layoutAdvanced ? config.lineHeight : nil
                characterSpacing = config.layoutAdvanced ? config.characterSpacing : nil
                hideFurigana = config.readerHideFurigana
                dark = colorScheme == .dark
                let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
                color = UIColor.label.resolvedColor(with: traits).hexString
            }
        }
        private var styleInputs: StyleInputs?
        /// A selected font that is still downloading has no file yet; keep looking until it arrives.
        private var awaitingFontFile = false

        private func stylesheet(_ inputs: StyleInputs) -> String {
            let fontFace = ReaderTextStyle.fontFaceCSS(font: inputs.font, verticalWriting: false)
            awaitingFontFile = fontFace.isEmpty && !FontManager.defaultFonts.contains(inputs.font)
            // Reserve the rail, outline and pill in every row so changing lines never moves text.
            // The WebView is transparent, so use the host's appearance for both opaque palettes.
            return """
                \(fontFace)
                \(ReaderTextStyle.lineBoxCSS)
                html {
                    color-scheme: \(inputs.dark ? "dark" : "light");
                    --current-fill: \(inputs.dark ? "#123b69" : "#cfe4ff");
                    --accent: \(inputs.dark ? "#81c4ff" : "#0052ad");
                    --pill-ink: \(inputs.dark ? "#001d3e" : "#fff");
                }
                body {
                    \(ReaderTextStyle.typographyDeclarations(font: inputs.font, size: inputs.size,
                        lineHeight: inputs.lineHeight, characterSpacing: inputs.characterSpacing, color: inputs.color))
                    margin: 0; padding: 16px; writing-mode: horizontal-tb; overflow-wrap: break-word;
                }
                #transcript { max-width: 720px; margin: 0 auto; }
                article {
                    padding: 10px 10px 10px 6px; margin-bottom: 12px; border-radius: 12px;
                    border: 2px solid transparent; border-left-width: 6px; background: rgba(128,128,128,.06);
                }
                article.current { background: var(--current-fill); border-color: var(--accent); }
                p.japanese { margin: 8px 0 0; }
                button {
                    appearance: none; display: block; background: none; border: 0; padding: 0;
                    width: fit-content; min-height: 44px; min-width: 44px; margin: -10px 0 -4px; color: var(--accent);
                    font: 600 14px/18px -apple-system; font-variant-numeric: tabular-nums;
                }
                button span { display: inline-block; padding: 4px 10px; border-radius: 14px; }
                article.current button span { background: var(--accent); color: var(--pill-ink); }
                .english { display: none; margin-top: 8px; font: 17px -apple-system; opacity: .65; }
                .show-english .english { display: block; }
                ::highlight(hoshi-selection) { background-color: rgba(160,160,160,.4); color: inherit; }
                \(ReaderTextStyle.rubyCSS(hidden: inputs.hideFurigana))
                """
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let webView, ready, !webView.scrollView.isDecelerating else { return }
            let point = gesture.location(in: webView)
            webView.callAsyncJavaScript("window.hoshiTranscript.selectAt(x, y, maxLength)", arguments: ["x": point.x, "y": point.y, "maxLength": max(1, parent.config.scanLength)], in: nil, in: .page) { _ in }
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            webView?.evaluateJavaScript("window.hoshiTranscript.userScrolled()") { _, _ in }
            clearSelection()
            parent.onScroll()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame else { return }
            if message.name == "podcastAnchor" {
                guard ready, !parent.following, let anchor = message.body as? [String: Any],
                      let id = anchor["id"] as? String, id.hasPrefix("podcast-line-"),
                      let index = Int(id.dropFirst("podcast-line-".count)), parent.transcript.lines.indices.contains(index),
                      let top = anchor["top"] as? Double, top.isFinite else { return }
                readingAnchor = ["id": id, "top": top]
            } else if message.name == "podcastPlay", let index = message.body as? Int,
               parent.transcript.lines.indices.contains(index) {
                clearSelection()
                parent.onPlay(index)
            } else if message.name == "podcastOutside" {
                clearSelection()
                parent.onTapOutside()
            } else if message.name == "textSelected",
                      let body = message.body as? [String: Any],
                      let selectionID = body["selectionId"] as? Int,
                      let paragraph = body["paragraphId"] as? String, paragraph.hasPrefix("podcast-text-"),
                      let index = Int(paragraph.dropFirst("podcast-text-".count)),
                      parent.transcript.lines.indices.contains(index),
                      let text = body["text"] as? String, let sentence = body["sentence"] as? String,
                      let rect = body["rect"] as? [String: CGFloat],
                      let x = rect["x"], let y = rect["y"], let width = rect["width"], let height = rect["height"] {
                // Record every tap before the next message can cancel the lookup task.
                let offset = (body["lineOffset"] as? Int).flatMap {
                    (0..<parent.transcript.lines[index].text.utf16.count).contains($0) ? $0 : nil
                }
                parent.onWordTap(index, offset)
                selectionTask?.cancel()
                selectionEpoch += 1
                let request = selectionEpoch
                selectionTask = Task { [weak self] in
                    guard let self, let webView = self.webView, request == self.selectionEpoch else { return }
                    let selection = SelectionData(text: text, sentence: sentence,
                        rect: CGRect(x: x, y: y, width: width, height: height),
                        precedingText: body["precedingText"] as? String ?? "")
                    let matched = await self.parent.onSelect(index, selection)
                    guard !Task.isCancelled, request == self.selectionEpoch else { return }
                    if let matched {
                        _ = try? await webView.evaluateJavaScript("window.hoshiSelection.highlightSelection(\(matched), \(selectionID))")
                    } else {
                        _ = try? await webView.evaluateJavaScript("window.hoshiTranscript.clearSelection(\(selectionID))")
                    }
                }
            }
        }

        func clearSelection() {
            selectionEpoch += 1
            selectionTask?.cancel()
            webView?.evaluateJavaScript("window.hoshiTranscript?.clearSelection()") { _, _ in }
        }
        func cancel() {
            epoch += 1
            readingTask?.cancel()
            clearSelection()
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            decisionHandler(navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
        }
    }
}
