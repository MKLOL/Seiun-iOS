// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import Textual
import ViewerCore

// Only the detached video window opts in. Manga and the regular translation
// popup also use cardFontScale, but their grammar views keep system sizes.
extension EnvironmentValues {
    @Entry var studyWindowGrammarScale: Double = 1
}

private struct GrammarFont: ViewModifier {
    let style: Font.TextStyle

    #if SEIUN_MAC_BUILD
    @Environment(\.studyWindowGrammarScale) private var scale

    func body(content: Content) -> some View {
        if scale == 1 {
            content.font(.system(style))
        } else if style == .title2 {
            // CardFont uses the body size for styles outside the card.
            content.font(.system(size: UIFont.preferredFont(forTextStyle: .title2).pointSize * scale))
        } else {
            content.modifier(CardFont(style: style)).environment(\.cardFontScale, scale)
        }
    }
    #else
    func body(content: Content) -> some View { content.font(.system(style)) }
    #endif
}

/// Keep these separate from the translation so links cannot alter playback, the transcript
/// or the Markdown a learner exports. Each lesson has an application specific to this cue.
struct VideoGrammarLinks: View {
    let cache: VideoGrammarCache
    let subject: VideoGrammarCache.Subject
    let source: String
    let translation: String
    let refresh: Bool
    @Binding var selected: VideoGrammarNotes.Match?
    var session: () -> HttpSyncConfig = { HttpSyncSettingsStore.shared.currentConfig() }

    #if SEIUN_MAC_BUILD
    var bundled: MacStudyGrammar = .shared
    #endif

    private struct Request: Equatable {
        let subject: VideoGrammarCache.Subject
        let generation: UInt64
        let source: String
        let translation: String
    }
    @State private var result: (request: Request, matches: [VideoGrammarNotes.Match])?

    var body: some View {
        let config = session()
        let request = Request(subject: subject, generation: config.generation,
                              source: source, translation: translation)
        #if SEIUN_MAC_BUILD
        let available = config.isConfigured || bundled.available
        #else
        let available = config.isConfigured
        #endif
        if available {
            VStack(spacing: 0) {
                if let result, result.request == request { links(result.matches) }
            }
            .task(id: request) {
                var fallback: [VideoGrammarNotes.Match] = []
                #if SEIUN_MAC_BUILD
                if bundled.available {
                    fallback = await bundled.matches(for: subject, translation: translation, source: source)
                    guard !Task.isCancelled, session().generation == request.generation else { return }
                    if !fallback.isEmpty { result = (request, fallback) }
                }
                guard config.isConfigured else { return }
                #endif
                if let notes = await cache.cached(config, for: subject) {
                    await show(notes, for: request, fallback: fallback)
                }
                // History may include hundreds of videos. Scrolling it only reads cached notes.
                guard refresh, !Task.isCancelled else { return }
                let client = HttpSyncKvClient(baseURL: config.baseURL, bearerToken: config.token)
                if let notes = await cache.refresh(config, for: subject, client: client) {
                    await show(notes, for: request, fallback: fallback)
                }
            }
        }
    }

    private func show(_ notes: VideoGrammarNotes, for request: Request, fallback: [VideoGrammarNotes.Match]) async {
        let matches = await notes.matches(translation: translation, source: source)
        guard !Task.isCancelled, session().generation == request.generation else { return }
        // A sync revision may describe a different translation of the same line.
        result = (request, matches.isEmpty ? fallback : matches)
    }

    @ViewBuilder private func links(_ matches: [VideoGrammarNotes.Match]) -> some View {
        if !matches.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                Label("Grammar lessons", systemImage: "book")
                    .modifier(GrammarFont(style: .headline))
                    .accessibilityAddTraits(.isHeader)
                ForEach(matches) { match in
                    Button {
                        selected = match
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(verbatim: match.title)
                                    .modifier(GrammarFont(style: .body)).fontWeight(.semibold)
                                    .foregroundStyle(.tint)
                                Text(verbatim: match.note)
                                    .modifier(GrammarFont(style: .subheadline))
                                    .foregroundStyle(.primary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .padding(12)
                        .frame(minHeight: 44)
                        .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the lesson")
                    .accessibilityIdentifier("video-grammar-link-\(match.id)")
                }
            }
        }
    }
}

/// Keep the library's paragraph, table and list structure. Only standalone examples
/// with explicit readings use the subtitle renderer. Markdown is parsed and sanitized
/// once, before any text from a lesson is displayed.
enum GrammarLessonBlock {
    case text(AttributedString)
    case example([RubyToken], String)

    @MainActor static func content(_ markdown: String) -> [Self] {
        guard let document = try? TranslationMarkdownParser().attributedString(for: markdown) else {
            return [.text(AttributedString(markdown))]
        }
        var result: [Self] = []
        var article = AttributedString()
        func flush() {
            if !article.characters.isEmpty {
                result.append(.text(article))
                article = AttributedString()
            }
        }
        for (intent, range) in document.runs[\.presentationIntent] {
            let part = document[range]
            guard let components = intent?.components, components.count == 1 else {
                article.append(AttributedString(part))
                continue
            }
            switch components[0].kind {
            case .header:
                let title = String(part.characters)
                if !title.isEmpty, title.count <= 3, title.allSatisfy(\.isNumber), let run = part.runs.first {
                    article.append(AttributedString("Part " + title, attributes: run.attributes))
                } else {
                    article.append(AttributedString(part))
                }
            case .paragraph:
                if let example = example(in: part) {
                    flush()
                    result.append(example)
                } else {
                    article.append(AttributedString(part))
                }
            default:
                article.append(AttributedString(part))
            }
        }
        flush()
        return result
    }

    private static func example(in paragraph: AttributedSubstring) -> Self? {
        // Leave prose, code and rich inline formatting entirely with Textual.
        let breaks: InlinePresentationIntent = [.lineBreak, .softBreak]
        guard paragraph.runs.allSatisfy({ ($0.inlinePresentationIntent ?? []).subtracting(breaks).isEmpty }) else { return nil }
        var text = ""
        for run in paragraph.runs {
            if run.inlinePresentationIntent?.contains(.softBreak) == true { text += "\n" }
            else { text += String(paragraph[run.range].characters) }
        }
        let lines = text.split(separator: "\n", maxSplits: 1)
        guard let first = lines.first, first.count <= 500, first.contains("（") || first.contains("("),
              first.range(of: "[A-Za-z]", options: .regularExpression) == nil else { return nil }
        let tokens = Furigana.tokens(String(first))
        guard tokens.contains(where: { !$0.isAutomaticReading && $0.reading != nil }) else { return nil }
        return .example(tokens, lines.count > 1 ? String(lines[1]) : "")
    }
}

/// Textual accepts a MarkupParser as the source of an already parsed document.
private struct LessonArticle: MarkupParser {
    let content: AttributedString
    func attributedString(for input: String) throws -> AttributedString { content }
}

private struct GrammarLessonBody: View {
    let markdown: String
    @Environment(\.studyWindowGrammarScale) private var exampleScale
    @ScaledMetric(relativeTo: .body) private var exampleSize: CGFloat = 20
    @State private var blocks: [GrammarLessonBlock] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case let .text(article):
                    StructuredText(String(article.characters), parser: LessonArticle(content: article))
                        .textual.tableStyle(.overflow(relativeWidth: 3))
                        .textual.structuredTextStyle(HoshiMarkdownStyle(
                            useUniformTextSize: AiChatSettingsStore.shared.useUniformMarkdownTextSize
                        ))
                        .modifier(GrammarFont(style: .body))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case let .example(tokens, translation):
                    VStack(alignment: .leading, spacing: 6) {
                        VideoFuriganaText(tokens: tokens, fontSize: exampleSize * exampleScale)
                        if !translation.isEmpty {
                            Text(verbatim: translation)
                                .modifier(GrammarFont(style: .body))
                                .foregroundStyle(.secondary)
                                .lineSpacing(3)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("grammar-example")
                }
            }
        }
        .onChange(of: markdown, initial: true) { _, value in blocks = GrammarLessonBlock.content(value) }
    }
}

struct VideoGrammarLesson: View {
    let match: VideoGrammarNotes.Match
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(verbatim: match.title)
                        .modifier(GrammarFont(style: .title2)).fontWeight(.bold)
                        .accessibilityAddTraits(.isHeader)
                    VStack(alignment: .leading, spacing: 10) {
                        Label("In this line", systemImage: "text.quote").modifier(GrammarFont(style: .headline)).foregroundStyle(.tint)
                        Text(verbatim: match.source).modifier(GrammarFont(style: .headline)).lineSpacing(3)
                        Text(verbatim: match.note).modifier(GrammarFont(style: .body)).lineSpacing(3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                    #if SEIUN_MAC_BUILD
                    if let page = MacLessonReader.academy[match.id] {
                        NavigationLink {
                            MacLessonReader(page: page)
                        } label: {
                            Label("Open full Migaku lesson", systemImage: "book")
                        }
                        .accessibilityIdentifier("study-migaku-lesson")
                    }
                    #endif
                    GrammarLessonBody(markdown: match.markdown)
                        .id(match.markdown)
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(20)
            }
            .seiunScreen()
            .navigationTitle("Grammar lesson")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("video-grammar-done")
                }
            }
        }
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .presentationSizing(.page)
        .presentationDragIndicator(.visible)
    }
}
