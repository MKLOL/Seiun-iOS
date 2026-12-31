// SPDX-License-Identifier: GPL-3.0-or-later
#if SEIUN_MAC_BUILD
import SwiftUI
import WebKit

/// Use the owner's existing offline reader for course navigation, search,
/// furigana, illustrations and spoken examples. No connection to Book Sync.
struct MacLessonReader: View {
    private static let root = Bundle.main.bundleURL.appending(path: "SeiunMacGrammar/Course")
    static let index: URL? = {
        let file = root.appending(path: "Start Here.html")
        return contains(file) ? file : nil
    }()
    static let academy: [Int: URL] = {
        guard index != nil, let data = try? Data(contentsOf: root.appending(path: "academy.json")),
              let paths = try? JSONDecoder().decode([Int: String].self, from: data) else { return [:] }
        return paths.compactMapValues { path in
            let file = root.appending(path: path)
            return contains(file) ? file : nil
        }
    }()

    static func contains(_ url: URL) -> Bool {
        contains(url, under: root)
    }

    static func contains(_ url: URL, under directory: URL) -> Bool {
        guard url.isFileURL, (url.host ?? "").isEmpty, url.pathExtension == "html" else { return false }
        let folder = directory.resolvingSymlinksInPath().standardizedFileURL
        let file = url.resolvingSymlinksInPath().standardizedFileURL
        guard file.path.hasPrefix(folder.path + "/"), file.pathExtension == "html" else { return false }
        return (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    /// SwiftUI supplies the entry page. Links inside WebKit change the visible
    /// lesson without changing that entry page. Retry once per explicit open.
    struct Navigation {
        private var entry: URL?
        private(set) var current: URL?
        private var retried = false

        mutating func open(_ url: URL) -> Bool {
            guard entry != url else { return false }
            entry = url
            current = url
            retried = false
            return true
        }

        mutating func committed(_ url: URL, under directory: URL) {
            guard entry != nil, MacLessonReader.contains(url, under: directory) else { return }
            current = url
        }

        mutating func retry(under directory: URL) -> URL? {
            guard !retried, let current, MacLessonReader.contains(current, under: directory) else { return nil }
            retried = true
            return current
        }
    }

    let page: URL

    var body: some View {
        Reader(page: page)
            .navigationTitle("Migaku")
            .navigationBarTitleDisplayMode(.inline)
    }

    private struct Reader: UIViewRepresentable {
        let page: URL

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeUIView(context: Context) -> WKWebView {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            let web = WKWebView(frame: .zero, configuration: configuration)
            web.navigationDelegate = context.coordinator
            web.allowsBackForwardNavigationGestures = true
            context.coordinator.prepare(web)
            return web
        }

        func updateUIView(_ uiView: WKWebView, context: Context) {
            context.coordinator.show(page, in: uiView)
        }

        static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
            coordinator.navigation = Navigation()
            uiView.pauseAllMediaPlayback()
            uiView.stopLoading()
            uiView.navigationDelegate = nil
        }

        @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
            var navigation = Navigation()
            private var ready = false
            private weak var errorLabel: UILabel?

            private func showError(in web: WKWebView) {
                guard errorLabel == nil else { return }
                let message = UILabel(frame: web.bounds)
                message.text = "Couldn’t open the offline lesson. Close it and try again."
                message.textAlignment = .center
                message.numberOfLines = 0
                message.backgroundColor = .systemBackground
                message.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                web.addSubview(message)
                errorLabel = message
            }

            // Navigation policy alone does not cover images, stylesheets, scripts
            // or fetches. Never start a lesson until the offline rules are installed.
            func prepare(_ web: WKWebView) {
                let rules = #"""
                    [{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
                     {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}}]
                    """#
                WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: "SeiunOfflineLessons", encodedContentRuleList: rules
                ) { [weak self, weak web] list, _ in
                    guard let self, let web else { return }
                    guard let list else {
                        MacStudyLog.action("lesson.offlineRules.failed")
                        self.showError(in: web)
                        return
                    }
                    web.configuration.userContentController.add(list)
                    self.ready = true
                    self.loadRequest(in: web)
                }
            }

            func show(_ page: URL, in web: WKWebView) {
                guard navigation.open(page) else { return }
                loadRequest(in: web)
            }

            private func loadRequest(in web: WKWebView) {
                guard ready, let page = navigation.current, MacLessonReader.contains(page) else { return }
                errorLabel?.removeFromSuperview()
                web.loadFileURL(page, allowingReadAccessTo: MacLessonReader.root)
            }

            func webView(_ webView: WKWebView, didCommit _: WKNavigation!) {
                if let url = webView.url { navigation.committed(url, under: MacLessonReader.root) }
            }

            func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
                guard ready, navigation.current != nil else { return }
                guard let page = navigation.retry(under: MacLessonReader.root) else {
                    MacStudyLog.action("lesson.reload.exhausted")
                    showError(in: webView)
                    return
                }
                webView.loadFileURL(page, allowingReadAccessTo: MacLessonReader.root)
            }

            func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                         decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
                guard let url = navigationAction.request.url, MacLessonReader.contains(url) else {
                    decisionHandler(.cancel)
                    return
                }
                decisionHandler(.allow)
            }
        }
    }
}
#endif
