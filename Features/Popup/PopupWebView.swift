//
//  PopupWebView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import WebKit

class AudioHandler: NSObject, WKURLSchemeHandler {
    private var tasks = Set<ObjectIdentifier>()
    
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let requestUrl = task.request.url,
              let components = URLComponents(url: requestUrl, resolvingAgainstBaseURL: false),
              let targetUrlString = components.queryItems?.first(where: { $0.name == "url" })?.value,
              let targetUrl = URL(string: targetUrlString) else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        
        let taskId = ObjectIdentifier(task)
        tasks.insert(taskId)
        
        Task {
            do {
                let request = URLRequest(url: targetUrl, timeoutInterval: 4)
                let (data, _) = try await URLSession.shared.data(for: request)
                
                await MainActor.run {
                    guard self.tasks.contains(taskId) else { return }
                    
                    let response = HTTPURLResponse(
                        url: requestUrl,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Access-Control-Allow-Origin": "*",
                            "Content-Type": "application/json"
                        ]
                    )!
                    task.didReceive(response)
                    task.didReceive(data)
                    task.didFinish()
                    self.tasks.remove(taskId)
                }
            } catch {
                await MainActor.run {
                    guard self.tasks.contains(taskId) else { return }
                    task.didFailWithError(error)
                    self.tasks.remove(taskId)
                }
            }
        }
    }
    
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        tasks.remove(ObjectIdentifier(task))
    }
}

class ImageHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let requestUrl = task.request.url,
              let components = URLComponents(url: requestUrl, resolvingAgainstBaseURL: false),
              let dictionary = components.queryItems?.first(where: { $0.name == "dictionary" })?.value,
              let mediaPath = components.queryItems?.first(where: { $0.name == "path" })?.value else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        
        LookupEngine.shared.withMediaFile(dictName: dictionary, mediaPath: mediaPath) { data in
            guard !data.isEmpty else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            
            let response = URLResponse(
                url: requestUrl,
                mimeType: mimeType(for: mediaPath),
                expectedContentLength: data.count,
                textEncodingName: nil
            )
            task.didReceive(response)
            task.didReceive(data)
            task.didFinish()
        }
    }
    
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
    
    private func mimeType(for path: String) -> String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "heic": return "image/heic"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }
}

extension EnvironmentValues {
    @Entry var localAnkiDuplicateChecks = false
}

struct PopupWebView: UIViewRepresentable {
    static let pool = SuiPopupWebViewPool(makeView: {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(AudioHandler(), forURLScheme: "audio")
        config.setURLSchemeHandler(ImageHandler(), forURLScheme: "image")
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.bounces = false
        web.scrollView.showsHorizontalScrollIndicator = false
        return web
    })

    let content: String
    let position: CGPoint
    var clearSelection: Bool
    var dictionaryStyles: [String: String] = [:]
    var lookupEntries: [[String: Any]] = []
    var cardStyle = PopupCardStyle()
    var isPreview = false
    var onFirstContent: (() -> Void)? = nil
    var onMine: (([String: String]) async -> MinedCard)? = nil
    var onPronounce: ((Bool) -> Void)? = nil
    var onLookupRedirect: ((String) async -> [[String: Any]])? = nil
    var onTextSelected: ((SelectionData) async -> Int?)? = nil
    var onTapOutside: (() -> Void)? = nil
    var onSwipeDismiss: (() -> Void)? = nil
    
    private static let selectionJs: String = {
        guard let url = Bundle.main.url(forResource: "selection", withExtension: "js"),
              let js = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return js
    }()
    
    private static let furiganaJs: String = {
        guard let url = Bundle.main.url(forResource: "furigana", withExtension: "js"),
              let js = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return js
    }()

    static let sharedPopup = (try? HoshiCore.call("dictionary.popup", payload: ["platform": "ios"]) as? [String: String]) ?? [:]

    static let popupJs: String = {
        guard let url = Bundle.main.url(forResource: "popup", withExtension: "js"),
              let js = try? String(contentsOf: url, encoding: .utf8) else {
            return ""
        }
        return (sharedPopup["script"] ?? "") + "\n" + js
    }()

    private static let popupCss = sharedPopup["style"] ?? ""

    private static let swipeDismissJs = """
    (function() {
        if (!window.swipeThreshold) {
            return;
        }
        var startX, startY;
        document.addEventListener('touchstart', function(e) {
            startX = e.touches[0].clientX;
            startY = e.touches[0].clientY;
        });
        document.addEventListener('touchend', function(e) {
            var dx = e.changedTouches[0].clientX - startX;
            var dy = e.changedTouches[0].clientY - startY;
            var hasSelection = window.getSelection().toString();
            
            if (Math.abs(dx) > window.swipeThreshold && Math.abs(dy) < 20 && !hasSelection) {
                webkit.messageHandlers.swipeDismiss.postMessage(null);
            }
        });
    })();
    """
    
    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }
    
    func makeUIView(context: Context) -> WKWebView {
        let webView = Self.pool.take()
        let config = webView.configuration
        // A WKUserScript supplies dictionary data outside the HTML parser and paints the
        // first definition as soon as the document is ready, before the navigation callback.
        var payload: [String: Any] = ["entries": lookupEntries, "styles": dictionaryStyles]
        if !isPreview, onMine != nil {
            let settings = AnkiManager.shared.popupSettings
            context.coordinator.initialAnki = settings
            context.coordinator.displayedAnki = settings
            context.coordinator.mobileWordRevision = AnkiManager.shared.mobileWordRevision
            payload["anki"] = settings.flags
            payload["ankiRevision"] = context.coordinator.id.uuidString
        }
        let payloadJSON = (try? JSONSerialization.data(withJSONObject: payload))
            .map { String(decoding: $0, as: UTF8.self) } ?? #"{"entries":[],"styles":{}}"#
        let initialRender = """
        (() => {
            try {
                if (typeof window.renderPopup === "function") {
                    const payload = \(payloadJSON);
                    if (payload.anki) {
                        Object.assign(window, payload.anki);
                        window.ankiRevision = payload.ankiRevision;
                    }
                    window.dictionaryStyles = payload.styles;
                    window.lookupEntries = payload.entries;
                    window.entryCount = payload.entries.length;
                    window.renderPopup();
                }
            } finally {
                webkit.messageHandlers.popupReady.postMessage("\(context.coordinator.id.uuidString)");
            }
        })();
        """
        config.userContentController.addUserScript(WKUserScript(source: initialRender,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        config.userContentController.add(context.coordinator, name: "popupReady")
        config.userContentController.add(context.coordinator, name: "textSelected")
        config.userContentController.add(context.coordinator, name: "tapOutside")
        config.userContentController.add(context.coordinator, name: "swipeDismiss")
        config.userContentController.add(context.coordinator, name: "playWordAudio")
        config.userContentController.add(context.coordinator, name: "cardInProgress")
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "mineEntry")
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "reconnectAnki")
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "pronounce")
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "duplicateCheck")
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "lookupRedirect")
        return webView
    }
    
    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.localAnkiDuplicateChecks = context.environment.localAnkiDuplicateChecks
        context.coordinator.cardNeedsLookup = context.environment.videoMiningContext != nil
        if !isPreview, onMine != nil {
            context.coordinator.refreshAnki(AnkiManager.shared.popupSettings)
        }
        webView.pageZoom = cardStyle.normalized.scale ?? 1
        if context.coordinator.fontScale != cardStyle.normalized.fontScale {
            context.coordinator.fontScale = cardStyle.normalized.fontScale
            context.coordinator.applyTypography(webView)
        }
        if !context.coordinator.wasLoaded {
            context.coordinator.redirectGeneration += 1
            context.coordinator.wasLoaded = true
            let html = constructHtml(content: content)
            context.coordinator.lastHTML = html
            webView.loadHTMLString(html, baseURL: nil)
        }
        
        if context.coordinator.clearSelection != clearSelection {
            context.coordinator.clearSelection = clearSelection
            webView.evaluateJavaScript("window.hoshiSelection.clearSelection()")
        }
    }
    
    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.selectionTask?.cancel()
        coordinator.pronunciationTask?.cancel()
        coordinator.active = false
        coordinator.releaseCards()
        coordinator.redirectGeneration += 1
        webView.navigationDelegate = nil
        coordinator.webView = nil
        Task {
            await WordAudioPlayer.shared.stop(id: coordinator.id)
        }
        pool.recycle(webView)
    }
    
    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
        var selectionTask: Task<Void, Never>?
        var pronunciationTask: Task<Bool, Never>?
        var redirectGeneration = 0
        var active = true
        var hasContent = false
        var parent: PopupWebView
        var localAnkiDuplicateChecks = false
        var cardNeedsLookup = false
        private var cards = Set<String>()
        weak var webView: WKWebView?
        var lastHTML: String?
        var fontScale: Double?
        var wasLoaded: Bool = false
        var clearSelection: Bool = false
        let id = UUID()
        var initialAnki: AnkiManager.PopupSettings?
        var displayedAnki: AnkiManager.PopupSettings?
        var mobileWordRevision = 0
        private lazy var ankiRevision = id.uuidString
        private let recovery = LostPageRecovery()
        init(parent: PopupWebView) {
            self.parent = parent
            super.init()
            LostPageRecovery.observeBecomingVisible(self, selector: #selector(popupBecameVisible))
            NotificationCenter.default.addObserver(self, selector: #selector(mobileDraftSaved(_:)),
                                                   name: AnkiManager.mobileDraftSaved, object: nil)
        }

        @objc private func mobileDraftSaved(_ notification: Notification) {
            guard active, hasContent, let draft = notification.object as? String else { return }
            webView?.callAsyncJavaScript("window.confirmAnkiDraft?.(draft)", arguments: ["draft": draft],
                                         in: nil, in: .page) { _ in }
        }

        func releaseCards() {
            cards.forEach(CardInProgress.shared.end)
            cards = []
        }

        /// Replace just the buttons, keeping scroll position, redirects and selections.
        func refreshAnki(_ settings: AnkiManager.PopupSettings) {
            let revision = AnkiManager.shared.mobileWordRevision
            guard active, hasContent, let webView else { return }
            defer { mobileWordRevision = revision }
            if displayedAnki == settings {
                guard revision != mobileWordRevision, !AnkiManager.shared.useAnkiConnect,
                      AnkiManager.shared.canAddNotes,
                      settings.firstField.map({ settings.fields[$0] == Handlebars.expression.rawValue }) != false else { return }
                webView.evaluateJavaScript("window.recheckMobileWords?.()")
                return
            }
            displayedAnki = settings
            ankiRevision = UUID().uuidString
            webView.callAsyncJavaScript("window.updateAnkiButtons?.(flags, revision)",
                                         arguments: ["flags": settings.flags, "revision": ankiRevision],
                                         in: nil, in: .page) { _ in }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard active else { return }
            releaseCards()
            selectionTask?.cancel()
            redirectGeneration += 1
            hasContent = false
            let visible = LostPageRecovery.isVisible(webView)
            let reload = recovery.shouldReload(visible: visible)
            DiagnosticsCollector.shared.pageProcessEnded("Dictionary popup", visible: visible, reloaded: reload)
            guard reload, let html = lastHTML else { return }
            webView.loadHTMLString(html, baseURL: nil)
        }

        @objc private func popupBecameVisible() {
            guard active, let webView, LostPageRecovery.isVisible(webView), recovery.becameVisible(),
                  let html = lastHTML else { return }
            webView.loadHTMLString(html, baseURL: nil)
        }

        func applyTypography(_ webView: WKWebView) {
            let scale = parent.cardStyle.normalized.fontScale ?? 1
            webView.evaluateJavaScript("document.documentElement.style.setProperty('--hoshi-popup-font-scale', '\(scale)')")
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
            guard active, message.frameInfo.isMainFrame, !parent.isPreview else { return (false, nil) }
            if !hasContent && message.name != "duplicateCheck" { return (nil, nil) }
            if message.name == "pronounce", let content = message.body as? [String: String] {
                if content["asked"] != nil { return (String(await WordAudioPlayer.shared.silences), nil) }
                parent.onPronounce?(content["autoplay"] == "1")
                pronunciationTask?.cancel()
                let generation = redirectGeneration
                let task = Task { [weak self] in
                    let now = await WordAudioPlayer.shared.silences
                    let silences = content["silences"].flatMap(UInt64.init) ?? now
                    guard let sound = await AnkiManager.wordRecording(content), !Task.isCancelled,
                          let self, self.active, self.redirectGeneration == generation else { return false }
                    let mode = content["mode"].flatMap(AudioPlaybackMode.init) ?? .interrupt
                    let played = await WordAudioPlayer.shared.playRecording(sound.data, extension: sound.fileExtension,
                                                                            requestedMode: mode, id: self.id, silences: silences)
                    if played { return true }
                    return await WordAudioPlayer.shared.silences != silences // kept quiet on purpose, which is no error
                }
                pronunciationTask = task
                return (await task.value, nil)
            }
            if message.name == "mineEntry", let content = message.body as? [String: String] {
                guard content["ankiRevision"] == ankiRevision,
                      displayedAnki == AnkiManager.shared.popupSettings,
                      AnkiManager.shared.canAddNotes else { return (false, nil) }
                if !cardNeedsLookup, let draft = content["mobileDraft"] { CardInProgress.shared.end(draft) }
                let card = await parent.onMine?(content) ?? MinedCard()
                return (["added": card.added, "pending": card.status == .pending,
                         "lacksAudio": card.lacksAudio, "pictureFailed": card.pictureFailed], nil)
            }
            if message.name == "reconnectAnki" {
                guard message.body as? String == ankiRevision,
                      displayedAnki == AnkiManager.shared.popupSettings else { return (false, nil) }
                await AnkiManager.shared.reconnectFromPopup()
                refreshAnki(AnkiManager.shared.popupSettings)
                return (AnkiManager.shared.canAddNotes, nil)
            }
            if message.name == "duplicateCheck", displayedAnki != AnkiManager.shared.popupSettings {
                return (message.body is [String] ? [String]() as Any : false, nil)
            }
            if message.name == "duplicateCheck", let words = message.body as? [String] {
                // Never send typed search results or their alternatives to a desktop.
                guard !localAnkiDuplicateChecks, AnkiManager.shared.useAnkiConnect else { return ([String](), nil) }
                return (Array(await AnkiManager.shared.duplicateWords(words)), nil)
            }
            if message.name == "duplicateCheck", let word = message.body as? String {
                if localAnkiDuplicateChecks, AnkiManager.shared.useAnkiConnect {
                    // Imported words and past saves don't establish a duplicate in the current
                    // AnkiConnect profile, deck or model. Let Anki check on the explicit Add.
                    return (false, nil)
                }
                return (await AnkiManager.shared.checkDuplicate(word: word), nil)
            }
            if message.name == "lookupRedirect", let query = message.body as? String {
                return (await lookupLink(query), nil)
            }
            return (nil, nil)
        }

        func lookupLink(_ query: String) async -> [[String: Any]] {
            selectionTask?.cancel()
            pronunciationTask?.cancel()
            // WebKit's async callbacks can start in a different order from the taps.
            // openPopupLookupLink numbers taps before sending them and discards stale
            // replies. Only invalidate the whole page here on dismissal or selection.
            let generation = redirectGeneration
            let entries = await parent.onLookupRedirect?(query) ?? []
            guard active, generation == redirectGeneration, !Task.isCancelled else { return [] }
            return entries
        }
        
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard active, message.frameInfo.isMainFrame else { return }
            if message.name == "popupReady" {
                guard message.body as? String == id.uuidString, !hasContent else { return }
                hasContent = true
                if let initialAnki {
                    // Process recovery replays the original WKUserScript as well.
                    displayedAnki = initialAnki
                    ankiRevision = id.uuidString
                    refreshAnki(AnkiManager.shared.popupSettings)
                }
                message.webView?.isHidden = false
                parent.onFirstContent?()
                if parent.onTextSelected != nil {
                    // Keep one process ready for the next stacked definition.
                    DispatchQueue.main.async { PopupWebView.pool.warmup() }
                }
                return
            }
            guard hasContent, !parent.isPreview else { return }
            if message.name == "cardInProgress" {
                guard let body = message.body as? [String: Any], let draft = body["draft"] as? String else { return }
                if body["making"] as? Bool == true {
                    cards.insert(draft)
                    CardInProgress.shared.begin(draft)
                } else {
                    cards.remove(draft)
                    CardInProgress.shared.end(draft)
                }
                return
            }
            // Each of these would close a lookup.
            if CardInProgress.shared.holdsLookup, ["tapOutside", "swipeDismiss", "textSelected"].contains(message.name) { return }
            if message.name == "tapOutside" {
                selectionTask?.cancel(); redirectGeneration += 1
                parent.onTapOutside?()
                message.webView?.evaluateJavaScript("window.hoshiSelection.clearSelection()")
            }
            else if message.name == "swipeDismiss" {
                selectionTask?.cancel(); redirectGeneration += 1
                parent.onSwipeDismiss?()
            }
            else if message.name == "textSelected" {
                guard let body = message.body as? [String: Any],
                      let text = body["text"] as? String,
                      let sentence = body["sentence"] as? String,
                      let rectData = body["rect"] as? [String: Any],
                      let x = rectData["x"] as? CGFloat,
                      let y = rectData["y"] as? CGFloat,
                      let w = rectData["width"] as? CGFloat,
                      let h = rectData["height"] as? CGFloat else {
                    return
                }
                let adjustedInset = message.webView?.scrollView.adjustedContentInset ?? .zero
                // DOM rectangles are CSS pixels; pageZoom changes their size in UIKit points.
                let zoom = message.webView?.pageZoom ?? 1
                let rect = CGRect(
                    x: parent.position.x + x * zoom + adjustedInset.left,
                    y: parent.position.y + y * zoom + adjustedInset.top,
                    width: w * zoom,
                    height: h * zoom
                )
                let selectionData = SelectionData(text: text, sentence: sentence, rect: rect,
                                                  precedingText: body["precedingText"] as? String ?? "")
                
                redirectGeneration += 1
                selectionTask?.cancel()
                selectionTask = Task {
                    if let count = await parent.onTextSelected?(selectionData), !Task.isCancelled {
                        _ = try? await message.webView?.evaluateJavaScript("window.hoshiSelection.highlightSelection(\(count))")
                    }
                }
            }
            else if message.name == "playWordAudio",
                    let content = message.body as? [String: Any],
                    let urlString = content["url"] as? String {
                let requestedMode = (content["mode"] as? String).flatMap(AudioPlaybackMode.init) ?? .interrupt
                Task(priority: .userInitiated) {
                    await WordAudioPlayer.shared.play(urlString: urlString, requestedMode: requestedMode, id: self.id)
                }
            }
        }
    }
    
    private func constructHtml(content: String) -> String {
        """
        <!DOCTYPE html>
        <html>
        <head>
            <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
            <style>\(Self.popupCss)
            :root { --hoshi-popup-font-scale: \(cardStyle.normalized.fontScale ?? 1); }
            body { font-size: calc(16px * var(--hoshi-popup-font-scale, 1)); }
            </style>
            <script>\(Self.selectionJs)</script>
            <script>\(Self.furiganaJs)</script>
            <script>\(Self.popupJs)</script>
        </head>
        <body>
            \(content)
            <script>\(Self.swipeDismissJs)</script>
            <div class="overlay">
                <div class="overlay-close" onclick="closeOverlay()">×</div>
                <div class="overlay-content"></div>
            </div>
        </body>
        </html>
        """
    }
}
