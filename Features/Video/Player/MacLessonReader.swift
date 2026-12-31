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
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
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
        url.isFileURL && url.pathExtension == "html" && url.standardizedFileURL.path.hasPrefix(root.path + "/")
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
            if MacLessonReader.contains(page) {
                web.loadFileURL(page, allowingReadAccessTo: MacLessonReader.root)
            }
            return web
        }

        func updateUIView(_ uiView: WKWebView, context: Context) {}

        static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
            uiView.pauseAllMediaPlayback()
            uiView.stopLoading()
            uiView.navigationDelegate = nil
        }

        final class Coordinator: NSObject, WKNavigationDelegate {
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
