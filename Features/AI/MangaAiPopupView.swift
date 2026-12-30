//
//  MangaAiPopupView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  The manga AI popup: shows the speech-bubble text, the model's reply (rendered as GitHub-flavored
//  Markdown by Textual), loading + error states, an optional screenshot thumbnail, and a per-book
//  history browser.
//
//  The card is an opaque system-background surface with primary-colored text (matching Android's
//  `surface`/`onSurface` popup). A translucent material over a mostly-white manga page washed the
//  reply out to near-invisible, whichever colour scheme was active.
//
//  Ported from Android features/ai/AiChatPopup.kt (AiChatPopupView + AiChatHistoryView). The
//  caller presents this as a full-screen overlay above the manga page.
//

import ImageIO
import SwiftUI
import UIKit
import Textual

struct MangaAiPopupView: View {
    @Bindable var controller: MangaAiController
    let book: BookMetadata
    let userConfig: UserConfig
    var coverURL: URL?
    var previewEntry: AiChatEntry?
    var inlinePreview = false

    @State private var settings = AiChatSettingsStore.shared
    @State private var showHistory = false
    @State private var lesson: VideoGrammarNotes.Match?
    @State private var historyEntries: [AiChatEntry]?
    /// Screenshot opened in the fullscreen pinch-zoom viewer, if any.
    @State private var zoomedScreenshot: UIImage?

    var body: some View {
        Group {
        if inlinePreview { card } else {
        GeometryReader { geometry in
            let isExpanded = PopupCardGeometry.isExpandedCanvas(size: geometry.size)
            let sideMargin: CGFloat = isExpanded ? 36 : 16
            let defaults = PopupCardGeometry.translationDefaults(in: geometry.size, isPad: isExpanded)
            let maxCardWidth = defaults.width
            let width = min(userConfig.translationCard.normalized.width ?? maxCardWidth, max(1, geometry.size.width - sideMargin * 2))
            let availableHeight = max(
                1,
                geometry.size.height - geometry.safeAreaInsets.top - geometry.safeAreaInsets.bottom - sideMargin * 2
            )
            let targetHeight = defaults.height
            let height = min(availableHeight, userConfig.translationCard.normalized.height ?? targetHeight)

            ZStack {
                // Dim + tap-to-dismiss backdrop.
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismiss() }

                card
                    .frame(width: width, height: height)

                // Fullscreen pinch-zoom viewer for a tapped screenshot, above everything.
                if let zoomed = zoomedScreenshot {
                    ZoomableScreenshotViewer(image: zoomed) { zoomedScreenshot = nil }
                        .transition(.opacity)
                        .zIndex(50)
                }
            }
        }
        }
        }
        .onAppear {
            guard previewEntry == nil else { return }
            // Opened from the reader's "Chat history" menu item → start in the history list.
            if controller.state == .browsingHistory { showHistory = true }
        }
        .sheet(item: $lesson) { VideoGrammarLesson(match: $0) }
        .onChange(of: HttpSyncSettingsStore.shared.currentConfig().generation) { _, _ in lesson = nil }
        .task(id: historyRequest) {
            guard let request = historyRequest else { historyEntries = nil; return }
            guard let folder = request.folder else { historyEntries = []; return }
            guard let log = await AiChatHistoryStore.shared.loadForDisplay(folder: folder),
                  !Task.isCancelled, request == historyRequest else { return }
            historyEntries = log.entries
            for item in AiChatRequests.shared.forBook(book) where !item.isRunning { item.seen = true }
        }
    }

    // MARK: - Card

    @ViewBuilder
    private var card: some View {
        ScaledCardContent(scale: userConfig.translationCard.normalized.scale ?? 1) {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                // Lazy so a long history instantiates (and decodes thumbnails for) only the rows
                // actually scrolled into view, instead of all entries at once.
                LazyVStack(alignment: .leading, spacing: 12) {
                    if showHistory || controller.state == .browsingHistory {
                        historyBody
                    } else {
                        currentBody
                    }
                }
                .padding(16)
            }
            .scrollIndicators(.visible)
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        }
        .tint(Color.seiunAccent)
        .environment(\.cardFontScale, userConfig.translationCard.normalized.fontScale ?? 1)
        .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 24, y: 8)
        // Swallow taps so they don't fall through to the dismiss backdrop.
        .contentShape(Rectangle())
        .onTapGesture { }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(headerTitle)
                .modifier(CardFont(style: .headline))
            Spacer()
            // Selection in the reply is off (see `responseText`), so offer a one-tap copy.
            if !showHistory, case .result(let entry) = controller.state {
                Button {
                    UIPasteboard.general.string = AiThinkingTextSanitizer.strip(entry.response)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("Copy reply")
                .accessibilityLabel("Copy reply")
                .accessibilityIdentifier("translation-copy-reply")
            }
            Button {
                settings.setUseUniformMarkdownTextSize(!settings.useUniformMarkdownTextSize)
            } label: {
                Image(systemName: "textformat.size")
                    .foregroundStyle(settings.useUniformMarkdownTextSize ? Color.seiunAccent : Color.primary)
            }
            .help(settings.useUniformMarkdownTextSize
                  ? "Use Markdown heading sizes"
                  : "Use default text size")
            .accessibilityLabel(settings.useUniformMarkdownTextSize
                                ? "Use Markdown heading sizes"
                                : "Use default text size")
            if controller.state != .browsingHistory {
                Button {
                    showHistory.toggle()
                } label: {
                    Image(systemName: showHistory ? "bubble.left.and.bubble.right" : "clock.arrow.circlepath")
                }
                .help(showHistory ? "Back to chat" : "History")
                .accessibilityLabel(showHistory ? "Back to chat" : "History")
                .accessibilityIdentifier("translation-history-toggle")
            }
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Close translation")
        }
        .padding(16)
        .disabled(previewEntry != nil)
    }

    /// The card title reflects the actual backend selected for this request.
    private var headerTitle: String {
        if previewEntry != nil { return "Pre-translated" }
        if showHistory || controller.state == .browsingHistory { return "Translation history" }
        return controller.activeBackendName
    }

    // MARK: - Current exchange

    @ViewBuilder
    private var currentBody: some View {
        if let previewEntry { entryView(previewEntry) } else {
        switch controller.state {
        case .idle:
            EmptyView()
        case .loading(let bubbleText):
            bubbleHeader(bubbleText)
            ProgressView("Asking \(controller.activeBackendName)…")
                .modifier(CardFont(style: .subheadline))
        case .result(let entry):
            entryView(entry)
            if controller.isShowingPretranslation, book.resolvedContentType == .mokuro,
               let id = syncId(for: book) {
                // Match the untouched cached Markdown, before thinking-text filtering or layout.
                VideoGrammarLinks(cache: .shared, subject: .manga(syncID: id),
                                  source: entry.bubbleText, translation: entry.response,
                                  refresh: true, selected: $lesson)
            }
            // A pre-translated reply is instant and free, so it is what a tap shows. Offer the
            // live model for the times it isn't enough.
            if controller.isShowingPretranslation && settings.canTranslate {
                Button {
                    controller.askLive()
                } label: {
                    Label("Get a fresh translation", systemImage: "sparkles")
                        .modifier(CardFont(style: .subheadline))
                }
                .buttonStyle(.bordered)
                .padding(.top, 4)
            }
        case .error(let message):
            errorBody(message)
        case .browsingHistory:
            // Opened straight into history (from the reader menu); the history list is shown via
            // `showHistory`, so there's no "current" exchange to render here.
            EmptyView()
        }
    }

    }

    @ViewBuilder
    private func entryView(_ entry: AiChatEntry) -> some View {
        if let image = entry.screenshotImage {
            ScreenshotThumbnail(image: image, cacheKey: entry.id) { zoomedScreenshot = $0 }
        }
        if !entry.bubbleText.isEmpty {
            bubbleHeader(entry.bubbleText)
        }
        responseText(entry.response)
        if let debug = entry.debugInfo, !debug.isEmpty {
            Text(debug)
                .modifier(CardFont(style: .caption2))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func errorBody(_ message: String) -> some View {
        Text(message)
            .modifier(CardFont(style: .subheadline))
            .foregroundStyle(.red)
        // The "missing API key" failure already points at Settings; retrying would fail the same
        // way, so only offer Retry for other errors.
        if !(message.lowercased().hasPrefix("set your ") && message.lowercased().contains("api key")) {
            Button("Retry") { controller.retry() }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func bubbleHeader(_ text: String) -> some View {
        Text(text)
            .modifier(CardFont(style: .subheadline))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - History

    @ViewBuilder
    private var historyBody: some View {
        let pendingRequests = AiChatRequests.shared.forBook(book).filter { request in
            if case .result = request.state { return false }
            return true
        }
        ForEach(pendingRequests.reversed()) { request in
            VStack(alignment: .leading, spacing: 8) {
                Text(request.bubbleText).modifier(CardFont(style: .body))
                if request.isRunning {
                    HStack { ProgressView(); Text("Translating…") }
                } else if case .error(let message) = request.state {
                    Text(message).foregroundStyle(.secondary)
                    HStack {
                        Button("Retry") { request.retry?(); controller.follow(request); showHistory = false }
                        Button("Dismiss") { AiChatRequests.shared.dismissFailure(request) }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        }
        if historyEntries == nil && pendingRequests.isEmpty {
            ProgressView("Loading translation history…")
                .frame(maxWidth: .infinity)
        } else if historyEntries?.isEmpty == true && pendingRequests.isEmpty {
            Text("No translation history for this book yet.")
                .modifier(CardFont(style: .subheadline))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 24)
                .accessibilityIdentifier("translation-history-empty")
        }
        ForEach((historyEntries ?? []).reversed()) { entry in
            VStack(alignment: .leading, spacing: 8) {
                entryView(entry)
                HStack {
                    Spacer()
                    Button {
                        UIPasteboard.general.string = AiThinkingTextSanitizer.strip(entry.response)
                    } label: {
                        Label("Copy reply", systemImage: "doc.on.doc")
                            .modifier(CardFont(style: .caption))
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("translation-history-copy-reply")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    // MARK: - Response rendering

    /// Textual owns all Markdown parsing and rendering, including headings, lists, tables, links,
    /// block quotes, inline emphasis, and code blocks.
    @ViewBuilder
    private func responseText(_ response: String) -> some View {
        let visible = AiThinkingTextSanitizer.strip(response)
        StructuredText(visible, parser: TranslationMarkdownParser())
            .modifier(CardFont(style: .body))
            .textual.structuredTextStyle(
                HoshiMarkdownStyle(useUniformTextSize: settings.useUniformMarkdownTextSize)
            )
            .textual.highlighterTheme(.init(
                foregroundColor: DynamicColor(.primary),
                backgroundColor: DynamicColor(Color.primary.opacity(0.06))
            ))
            // Text selection is deliberately off. Textual's own `textual.textSelection` bridge
            // traps on iOS: UIKit's edit menu replays a boxed text position into a rebuilt layout
            // collection and the library hits "Index out of range" (gonzalezreal/textual#87,
            // unfixed as of 0.5.0) — that was the crash on long-pressing a word in the reply.
            // SwiftUI's native selection can't stand in: Textual covers every fragment with its
            // link-tap overlay, so the `Text` never sees the long press. The header's
            // "Copy reply" button covers getting the text out.
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Helpers

    private struct HistoryRequest: Equatable {
        let folder: String?
        let revision: Int
    }

    private var historyRequest: HistoryRequest? {
        guard previewEntry == nil, showHistory || controller.state == .browsingHistory else { return nil }
        return HistoryRequest(folder: book.folder, revision: AiChatRequests.shared.revision)
    }

    private func dismiss() {
        controller.dismiss()
    }

}

/// A history row's screenshot. These rows used to decode every screenshot at full resolution
/// (base64 → `UIImage`, ~12 MB of bitmap per full page) on the main thread on every render pass —
/// a screenshot-heavy history was a jetsam/watchdog kill on device. This decodes a downsampled
/// thumbnail once, off the main thread, through a small shared cache; the full-resolution image
/// is decoded only when the user taps to zoom.
private struct ScreenshotThumbnail: View {
    let image: AiChatImage
    let cacheKey: String
    let onOpenFull: (UIImage) -> Void

    @State private var thumbnail: UIImage?
    @State private var isOpeningFull = false

    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 48 // ~48 × ≤1 MB thumbnails; NSCache also evicts under pressure.
        return cache
    }()

    var body: some View {
        Group {
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.primary.opacity(0.05))
                    .overlay(ProgressView())
            }
        }
        .frame(maxHeight: 160)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .modifier(CardFont(style: .caption2))
                .padding(5)
                .background(.ultraThinMaterial, in: Circle())
                .padding(6)
        }
        .contentShape(Rectangle())
        // Tap to open fullscreen with pinch-zoom + pan (parity ask from Android).
        .onTapGesture { openFull() }
        .task(id: cacheKey) { await loadThumbnail() }
    }

    private func loadThumbnail() async {
        let key = "thumb:\(cacheKey)" as NSString
        if let cached = Self.cache.object(forKey: key) {
            thumbnail = cached
            return
        }
        let base64 = image.base64Data
        // 160 pt tall at 3x ≈ 480 px; 640 stays sharp on any screen at a few hundred KB decoded.
        let decoded = await Task.detached(priority: .utility) {
            decodeDownsampledScreenshot(base64: base64, maxPixelSize: 640)
        }.value
        guard let decoded else { return }
        Self.cache.setObject(decoded, forKey: key)
        thumbnail = decoded
    }

    private func openFull() {
        guard !isOpeningFull else { return }
        isOpeningFull = true
        let base64 = image.base64Data
        Task {
            let full = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let data = Data(base64Encoded: base64) else { return nil }
                return UIImage(data: data)
            }.value
            isOpeningFull = false
            if let full { onOpenFull(full) }
        }
    }
}

/// ImageIO downsampling: decodes straight to `maxPixelSize` without ever materialising the
/// full-resolution bitmap.
private nonisolated func decodeDownsampledScreenshot(base64: String, maxPixelSize: Int) -> UIImage? {
    guard let data = Data(base64Encoded: base64) else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
        return nil
    }
    return UIImage(cgImage: cgImage)
}

/// Translations can contain Markdown from a provider or imported book. Preserve its formatting
/// and captions, without opening links or fetching embedded remote images when a page is read.
struct TranslationMarkdownParser: MarkupParser {
    func attributedString(for input: String) throws -> AttributedString {
        var content = try AttributedStringMarkdownParser.markdown().attributedString(for: Self.separatingTables(input))
        content.link = nil
        content.imageURL = nil
        return content
    }

    /// A Markdown table goes on until a blank line, and the library has no setting for that. The
    /// `Grammar:` note of a study subtitle stands right below its word table, because a subtitle
    /// cannot hold a blank line, and was drawn as the table's last row. This only adds the missing
    /// blank line below a table whose rows start with a pipe, as Android does, and leaves code
    /// blocks alone; the library still reads all of the Markdown.
    private static func separatingTables(_ markdown: String) -> String {
        let codeOrTable = #/^[ \t]*(`{3,}|~{3,})[^\n`]*(?=\n|\z)(?s:.*?)(?:\n[ \t]*\1|\z)|^[ \t]*\|[^\n]*\n[ \t]*\|[ \t:|]*-[ \t:|\-]*\r?(?:\n[ \t]*\|[^\n]*)*\n(?=[ \t]*[^|\s])/#
            .anchorsMatchLineEndings().matchingSemantics(.unicodeScalar)
        return markdown.replacing(codeOrTable) { $0.0.unicodeScalars.last == "\n" ? $0.0 + "\n" : $0.0 }
    }
}

/// Textual library theme for AI replies on the opaque card: primary text in every node so it
/// stays legible in both colour schemes. This styles Textual's parsed nodes; it does not parse or
/// rewrite Markdown.
///
/// Shared with sentence mode's translation panel, which shows the same pre-translated reply.
struct HoshiMarkdownStyle: StructuredText.Style {
    let useUniformTextSize: Bool

    var inlineStyle: InlineStyle {
        let codeScale: CGFloat = useUniformTextSize ? 1 : 0.85
        return InlineStyle()
            .code(
                .monospaced,
                .fontScale(codeScale),
                .foregroundColor(.primary),
                .backgroundColor(Color.primary.opacity(0.08))
            )
            .emphasis(.italic, .foregroundColor(.primary))
            .link(.foregroundColor(.accentColor))
            .strong(.fontWeight(.semibold), .foregroundColor(.primary))
            .strikethrough(.strikethroughStyle(.single), .foregroundColor(.primary))
    }

    var headingStyle: HoshiMarkdownHeadingStyle {
        HoshiMarkdownHeadingStyle(useUniformTextSize: useUniformTextSize)
    }
    let paragraphStyle: StructuredText.GitHubParagraphStyle = .gitHub
    let blockQuoteStyle = HoshiMarkdownBlockQuoteStyle()
    let codeBlockStyle: StructuredText.GitHubCodeBlockStyle = .gitHub
    let listItemStyle: StructuredText.DefaultListItemStyle = .default
    let unorderedListMarker: StructuredText.HierarchicalSymbolListMarker = .hierarchical(
        .disc, .circle, .square
    )
    let orderedListMarker: StructuredText.DecimalListMarker = .decimal
    let tableStyle: StructuredText.GitHubTableStyle = .gitHub
    let tableCellStyle: StructuredText.GitHubTableCellStyle = .gitHub
    let thematicBreakStyle: StructuredText.GitHubThematicBreakStyle = .gitHub
}

struct HoshiMarkdownHeadingStyle: StructuredText.HeadingStyle {
    let useUniformTextSize: Bool
    private static let markdownScales: [CGFloat] = [2, 1.5, 1.25, 1, 0.875, 0.85]

    func makeBody(configuration: Configuration) -> some View {
        let level = min(max(configuration.headingLevel, 1), 6)
        let scale = useUniformTextSize ? 1 : Self.markdownScales[level - 1]
        configuration.label
            .foregroundStyle(.primary)
            .textual.fontScale(scale)
            .fontWeight(.semibold)
            .textual.blockSpacing(.fontScaled(top: 1.2, bottom: 0.5))
    }
}

struct HoshiMarkdownBlockQuoteStyle: StructuredText.BlockQuoteStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 3)
                .fill(Color.primary.opacity(0.35))
                .textual.frame(width: .fontScaled(0.2))
            configuration.label
                .foregroundStyle(.primary)
                .textual.padding(.horizontal, .fontScaled(1))
        }
    }
}


// MARK: - Fullscreen zoomable screenshot viewer

/// Fullscreen overlay showing one screenshot with native pinch-zoom + pan (UIScrollView-backed,
/// 1x-6x, double-tap toggles 1x/3x). Tap the close button or the dimmed border to dismiss.
struct ZoomableScreenshotViewer: View {
    let image: UIImage
    let onDismiss: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.85).ignoresSafeArea()
            ZoomableImageScrollView(image: image)
                .ignoresSafeArea()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .background(.black.opacity(0.72), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // The backing circle stays dark even over a light page in light mode.
            .environment(\.colorScheme, .dark)
            .accessibilityLabel("Close screenshot")
            .padding(.top, 5)
            .padding(.trailing, 9)
        }
    }
}

private struct ZoomableImageScrollView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomingImageScrollView {
        let scroll = ZoomingImageScrollView()
        scroll.setImage(image)
        return scroll
    }

    func updateUIView(_ uiView: ZoomingImageScrollView, context: Context) {
        uiView.setImage(image)
    }
}

private final class ZoomingImageScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var currentImage: UIImage?
    private var lastLayoutSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    func setImage(_ image: UIImage) {
        guard currentImage !== image else { return }
        currentImage = image
        imageView.image = image
        lastLayoutSize = .zero
        setZoomScale(1, animated: false)
        setNeedsLayout()
    }

    private func setup() {
        backgroundColor = .clear
        minimumZoomScale = 1
        maximumZoomScale = 6
        bouncesZoom = true
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        delegate = self

        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size.width > 0, bounds.size.height > 0 else { return }
        if bounds.size != lastLayoutSize || imageView.frame == .zero {
            lastLayoutSize = bounds.size
            layoutImage(resetZoom: true)
        }
        centerImage()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImage()
    }

    private func layoutImage(resetZoom: Bool) {
        guard let image = currentImage, image.size.width > 0, image.size.height > 0 else { return }
        let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let fittedSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        if resetZoom {
            minimumZoomScale = 1
            maximumZoomScale = 6
            zoomScale = 1
        }
        imageView.frame = CGRect(origin: .zero, size: fittedSize)
        contentSize = fittedSize
    }

    private func centerImage() {
        let horizontalInset = max((bounds.width - contentSize.width) / 2, 0)
        let verticalInset = max((bounds.height - contentSize.height) / 2, 0)
        contentInset = UIEdgeInsets(
            top: verticalInset,
            left: horizontalInset,
            bottom: verticalInset,
            right: horizontalInset
        )
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale + 0.01 {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let targetScale = min(maximumZoomScale, 3)
            let point = gesture.location(in: imageView)
            let rectSize = CGSize(width: bounds.width / targetScale, height: bounds.height / targetScale)
            let rect = CGRect(
                x: point.x - rectSize.width / 2,
                y: point.y - rectSize.height / 2,
                width: rectSize.width,
                height: rectSize.height
            )
            zoom(to: rect, animated: true)
        }
    }
}
