// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import Textual

#if SEIUN_MAC_BUILD
// Only the detached video window opts in. Manga and the regular translation
// popup also use cardFontScale, but their grammar views keep system sizes.
extension EnvironmentValues {
    @Entry var studyWindowGrammarScale: Double = 1
}
#endif

private struct GrammarFont: ViewModifier {
    let style: Font.TextStyle

    #if SEIUN_MAC_BUILD
    @Environment(\.studyWindowGrammarScale) private var scale

    func body(content: Content) -> some View {
        if scale == 1 {
            content.font(.system(style))
        } else if style == .title {
            // CardFont uses the body size for styles outside the card.
            content.font(.system(size: UIFont.preferredFont(forTextStyle: .title1).pointSize * scale))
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
        if config.isConfigured {
            VStack(spacing: 0) {
                if let result, result.request == request { links(result.matches) }
            }
            .task(id: request) {
                if let notes = await cache.cached(config, for: subject) {
                    await show(notes, for: request)
                }
                // History may include hundreds of videos. Scrolling it only reads cached notes.
                guard refresh, !Task.isCancelled else { return }
                let client = HttpSyncKvClient(baseURL: config.baseURL, bearerToken: config.token)
                if let notes = await cache.refresh(config, for: subject, client: client) {
                    await show(notes, for: request)
                }
            }
        }
    }

    private func show(_ notes: VideoGrammarNotes, for request: Request) async {
        let matches = await notes.matches(translation: translation, source: source)
        guard !Task.isCancelled, session().generation == request.generation else { return }
        result = (request, matches)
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

struct VideoGrammarLesson: View {
    let match: VideoGrammarNotes.Match
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(verbatim: match.title)
                        .modifier(GrammarFont(style: .title)).fontWeight(.bold)
                        .accessibilityAddTraits(.isHeader)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("In this line").modifier(GrammarFont(style: .headline)).foregroundStyle(.tint)
                        Text(verbatim: match.source).modifier(GrammarFont(style: .body)).fontWeight(.medium)
                        Text(verbatim: match.note).modifier(GrammarFont(style: .body))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                    // The translation parser strips all links and image URLs before layout.
                    StructuredText(match.markdown, parser: TranslationMarkdownParser())
                        .textual.tableStyle(.overflow(relativeWidth: 3))
                        .textual.structuredTextStyle(HoshiMarkdownStyle(
                            useUniformTextSize: AiChatSettingsStore.shared.useUniformMarkdownTextSize
                        ))
                        .modifier(GrammarFont(style: .body))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: 700, alignment: .leading)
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
        .presentationDragIndicator(.visible)
    }
}
