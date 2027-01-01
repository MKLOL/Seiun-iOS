// SPDX-License-Identifier: GPL-3.0-or-later
import CHoshiDicts
import CxxStdlib
import Foundation
import ViewerCore
import WebKit

/// Only keep the user's choice. Glossaries, pitch and media are resolved when exporting.
nonisolated struct StudyWordMatch: Codable, Equatable, Sendable {
    let expression: String
    let reading: String
    let matched: String
    /// Start of the surface in the displayed Japanese text, in UTF-16.
    let offset: Int

    /// Lookup folds inline readings away. Highlights and exported sentences use
    /// the displayed text, so a match can cover more than its lookup length.
    func displayRange(in text: String) -> NSRange? {
        let source = text as NSString
        guard !matched.isEmpty, offset >= 0, offset < source.length,
              source.rangeOfComposedCharacterSequence(at: offset).location == offset else { return nil }
        let suffix = source.substring(from: offset)
        let length = Furigana.originalExtent(matchedUTF16: matched.utf16.count, in: suffix)
        let range = NSRange(location: offset, length: length)
        guard let span = Range(range, in: text),
              Furigana.stripInlineReadings(String(text[span])) == matched else { return nil }
        return range
    }
}

@MainActor enum StudyWordLookup {
    /// Reordering or replacing dictionaries can change a definition without
    /// changing the spelling or reading of a saved word.
    struct Settings: Equatable {
        let revision: Int
        let scanLength: Int
        let maxResults: Int
        let audioSources: [String]

        init(_ config: UserConfig) {
            revision = DictionaryManager.shared.lookupRevision
            scanLength = config.scanLength
            maxResults = max(16, config.maxResults)
            audioSources = config.enabledAudioSources
        }
    }

    /// Re-tokenize the displayed text. Authored ruby can end part-way through a verb, and
    /// offsets of subsequent tokens in the original cue can include hidden readings.
    static func starts(in text: String, at offset: Int) -> [Int] {
        let source = text as NSString
        guard offset >= 0, offset < source.length else { return [] }
        let range = source.rangeOfComposedCharacterSequence(at: offset)
        guard range.location == offset, !JapaneseTap.scan(source.substring(with: range), limit: 1).isEmpty else { return [] }
        let tokens = Furigana.tokens(text)
        guard let i = tokens.firstIndex(where: {
            $0.offset <= offset && offset < $0.offset + $0.surface.utf16.count
        }) else { return [offset] }
        let token = tokens[i]
        var starts = [token.offset]
        // The system tokenizer can split 図書 / 館 or 読み / まし / た. Try
        // adjacent starts only when the dictionary can span the actual click.
        if i > 0, token.surface.count == 1 || token.isKana {
            let prior = tokens[i - 1]
            if prior.isAutomaticReading {
                starts.insert(prior.offset, at: 0)
                if i > 1, token.isKana, prior.isKana, tokens[i - 2].isAutomaticReading {
                    starts.insert(tokens[i - 2].offset, at: 0)
                }
            }
        }
        if offset != token.offset { starts.append(offset) }
        return starts
    }

    private static func match(_ hit: LookupResult, tap: VideoSubtitleTap) -> StudyWordMatch? {
        let surface = JapaneseTap.originalPrefix(tap.query, JapaneseTap.matched(hit))
        let expression = JapaneseTap.expression(hit)
        guard !expression.isEmpty, !surface.isEmpty, tap.query.hasPrefix(surface) else { return nil }
        return StudyWordMatch(expression: expression, reading: cxxStringToSwift(hit.term.reading),
                              matched: surface, offset: tap.offset)
    }

    static func choice(in text: String, at offset: Int, config: UserConfig,
                       tokens: [RubyToken] = []) async -> (word: StudyWordMatch, meaning: String?)? {
        guard let (word, hit) = await selection(in: text, at: offset, config: config, tokens: tokens) else { return nil }
        return (word, await meaning(of: hit))
    }

    /// Hover picks the same dictionary match as a click without rendering any glossaries.
    static func hoverRange(in text: String, at offset: Int, config: UserConfig, tokens: [RubyToken]) async -> NSRange? {
        let selected = await selection(in: text, at: offset, config: config, tokens: tokens)
        return selected?.word.displayRange(in: text)
    }

    private static func selection(in text: String, at offset: Int, config: UserConfig,
                                  tokens: [RubyToken]) async -> (word: StudyWordMatch, hit: LookupResult)? {
        let limit = config.scanLength, count = max(16, config.maxResults)
        for start in starts(in: text, at: offset) {
            guard !Task.isCancelled else { return nil }
            guard let tap = VideoSubtitleTap(text: text, offset: start, scanLength: limit) else { continue }
            let snapshot = await LookupEngine.shared.lookupTapAsync(tap.query, maxResults: count,
                scanLength: limit, precedingText: tap.precedingText)
            guard !Task.isCancelled, let first = snapshot.results.first, let word = match(first, tap: tap),
                  tap.endOffset(matched: word.matched) > offset else { continue }
            // A displayed automatic reading can break a tie between readings
            // of the same headword, but must not change the ranked headword.
            var position = 0
            for token in tokens {
                if position == start, token.surface == word.matched, let reading = token.reading,
                   !reading.isEmpty, reading != word.reading {
                    for hit in snapshot.results.dropFirst() {
                        guard let exact = match(hit, tap: tap), exact.matched == word.matched,
                              exact.reading == reading,
                              !token.isAutomaticReading || exact.expression == word.expression else { continue }
                        return (exact, hit)
                    }
                }
                position += token.surface.utf16.count
                if position > start { break }
            }
            return (word, first)
        }
        return nil
    }

    /// Compare the reading on the same kanji when only the kana ending
    /// changes. For example 行って can come from 行く or 行う.
    private static func stems(_ surface: String, _ reading: String) -> [String] {
        let token = RubyToken(surface: surface, reading: reading, offset: 0, isAutomaticReading: true)
        let segments = Furigana.displaySegments(for: token)
        guard segments.count > 1 else { return [] }
        return segments.compactMap { part in part.reading.map { part.surface + ":" + $0 } }
    }

    /// The table is a hint, never an Anki dictionary entry. Look up the actual
    /// sentence with the same context, scan length and result limit as export.
    static func choice(in text: String, row: StudyVocabulary.Row, config: UserConfig,
                       tokens: [RubyToken]) async -> (word: StudyWordMatch, meaning: String?)? {
        guard !row.surface.isEmpty, row.surface.utf16.count <= 128 else { return nil }
        let starts: [Int]
        if let range = row.range {
            guard let span = Range(range, in: text), text[span] == row.surface else { return nil }
            starts = [range.location]
        } else {
            // A lesson may list 渡る for 渡ろう. Only consider a few word starts
            // sharing its first glyph, and only trust native deinflection below.
            guard !text.contains(row.surface), row.surface.count > 1 else { return nil }
            var offsets = [Int]()
            var position = 0
            for token in tokens.isEmpty ? Furigana.tokens(text) : tokens {
                if token.surface.first == row.surface.first { offsets.append(position) }
                guard offsets.count <= 6 else { return nil }
                position += token.surface.utf16.count
            }
            starts = offsets
        }
        let limit = max(config.scanLength, row.range == nil ? 0 : row.surface.unicodeScalars.count)
        let reading = row.reading?.applyingTransform(.hiraganaToKatakana, reverse: true)
        var found: (StudyWordMatch, LookupResult)?
        for start in starts {
            guard !Task.isCancelled else { return nil }
            guard let tap = VideoSubtitleTap(text: text, offset: start, scanLength: limit) else { continue }
            let snapshot = await LookupEngine.shared.lookupTapAsync(tap.query, maxResults: max(16, config.maxResults),
                scanLength: limit, precedingText: tap.precedingText)
            guard !Task.isCancelled else { return nil }
            for hit in snapshot.results {
                guard let word = match(hit, tap: tap), let range = word.displayRange(in: text) else { continue }
                if let direct = row.range {
                    guard range == direct else { continue }
                } else {
                    guard word.expression == row.surface, !hit.trace.isEmpty else { continue }
                }
                // An inflected surface has a different spoken ending from its
                // dictionary reading. Require the reading for headwords and stems.
                if let reading {
                    let source = word.reading.isEmpty ? word.expression : word.reading
                    let pronunciation = source.applyingTransform(.hiraganaToKatakana, reverse: true) ?? source
                    if pronunciation != reading {
                        guard row.range != nil, !hit.trace.isEmpty else { continue }
                        let bases = stems(row.surface, reading)
                        let headword = stems(word.expression, pronunciation)
                        if !bases.isEmpty, !headword.isEmpty, bases != headword { continue }
                    }
                }
                guard found == nil else { return nil } // Ambiguous repeated inflection.
                found = (word, hit)
                break
            }
        }
        guard let (word, hit) = found else { return nil }
        return (word, await meaning(of: hit))
    }

    /// A saved reading is part of the choice, even if dictionary ranking changed.
    private static func resolve(_ word: StudyWordMatch, in text: String, config: UserConfig) async throws
        -> (hit: LookupResult, styles: [String: String]) {
        try Task.checkCancellation()
        let limit = max(config.scanLength, word.matched.unicodeScalars.count)
        guard let tap = VideoSubtitleTap(text: text, offset: word.offset, scanLength: limit),
              tap.query.hasPrefix(word.matched) else { throw Failure.wordChanged }
        let snapshot = await LookupEngine.shared.lookupTapAsync(tap.query, maxResults: max(16, config.maxResults),
            scanLength: limit, precedingText: tap.precedingText)
        try Task.checkCancellation()
        guard let hit = snapshot.results.first(where: { match($0, tap: tap) == word }) else { throw Failure.wordChanged }
        return (hit, snapshot.styles)
    }

    static func meaning(for word: StudyWordMatch, in text: String, config: UserConfig) async -> String? {
        guard let entry = try? await resolve(word, in: text, config: config) else { return nil }
        return await meaning(of: entry.hit)
    }

    private static func meaning(of hit: LookupResult) async -> String? {
        for gloss in hit.term.glossaries.prefix(4) {
            guard !Task.isCancelled else { return nil }
            if let text = await preview(cxxStringToSwift(gloss.glossary)) { return text }
        }
        return nil
    }

    /// Common string glosses need no web view. Structured entries use the
    /// popup's own renderer in an unattached element without loading media.
    static func preview(_ content: String) async -> String? {
        let text: String
        if let strings = try? JSONDecoder().decode([String].self, from: Data(content.utf8)) {
            text = strings.prefix(4).joined(separator: " · ")
        } else {
            guard let formatterScript, !Task.isCancelled else { return nil }
            let value = try? await formatter.callAsyncJavaScript(bootstrap + #"""
                let node;
                try { node = JSON.parse(content); } catch { node = content; }
                const root = document.createElement('div');
                renderStructuredContent(root, node, null, null, true);
                root.querySelectorAll('rt,rp,img,.gloss-image-container,style,script').forEach(el => el.remove());
                root.querySelectorAll('br').forEach(el => el.replaceWith(' '));
                const list = root.querySelector('[data-sc-content="glossary"], .glossary-list') || root;
                const items = Array.from(list.querySelectorAll('li')).slice(0,4);
                return items.length ? items.map(el => el.textContent.trim()).join(' · ') : list.textContent;
                """#, arguments: ["source": formatterScript, "content": content], in: nil, contentWorld: .page)
            guard let result = value as? String else { return nil }
            text = result
        }
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty else { return nil }
        return clean.count > 180 ? String(clean.prefix(179)) + "…" : clean
    }

    static func content(for word: StudyWordMatch, in text: String, config: UserConfig) async throws -> [String: String] {
        let (hit, styles) = try await resolve(word, in: text, config: config)
        var entry = DictionaryEntry.entryDict(from: hit)
        guard let range = word.displayRange(in: text) else { throw Failure.wordChanged }
        entry["matched"] = word.matched
        var content = try await format(entry: entry, styles: styles, flags: AnkiManager.shared.popupSettings.flags)
        content["matched"] = (text as NSString).substring(with: range)
        return content
    }

    nonisolated private enum Failure: LocalizedError {
        case wordChanged, formatting
        var errorDescription: String? {
            switch self {
            case .wordChanged: "The saved word or reading is unavailable. Check your dictionaries."
            case .formatting: "Could not prepare the dictionary fields for Anki."
            }
        }
    }

    /// Blank nonpersistent document, with the popup's audio handler but no native Anki bridge.
    /// Previews and card formatting stay offline. Only confirmed exports ask for pronunciation.
    private static let cache = FormatterCache()
    private static var formatter: WKWebView { cache.view }

    /// A memory-pressure termination must not leave the next batch with a dead
    /// document. Recreate on demand, without repeating any in-flight submission.
    @MainActor private final class FormatterCache: NSObject, WKNavigationDelegate {
        private var current: WKWebView?
        var view: WKWebView {
            if let current { return current }
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.setURLSchemeHandler(AudioHandler(), forURLScheme: "audio")
            let web = WKWebView(frame: .zero, configuration: configuration)
            web.navigationDelegate = self
            current = web
            return web
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if current === webView { current = nil }
        }
    }

    private static let formatterScript: String? = {
        guard let url = Bundle.main.url(forResource: "furigana", withExtension: "js"),
              let furigana = try? String(contentsOf: url, encoding: .utf8),
              !PopupWebView.popupJs.isEmpty else { return nil }
        return furigana + "\n" + PopupWebView.popupJs
    }()

    private static let bootstrap = """
            if (typeof mineEntry !== 'function') {
                const script = document.createElement('script');
                script.textContent = source;
                document.head.appendChild(script);
                window.webkit = {messageHandlers: {mineEntry: {postMessage: content => content}}};
            }
            """

    /// Each request reuses the popup's URL expansion and response validation, but gives
    /// JavaScript only one provider. Stop and settings changes can prevent the next request.
    static func pronunciationURL(for word: StudyWordMatch, sources: [String],
                                 while allowed: () -> Bool) async throws -> String? {
        guard let formatterScript else { throw Failure.formatting }
        for provider in sources {
            guard !Task.isCancelled, allowed() else { throw CancellationError() }
            let value = try await formatter.callAsyncJavaScript(bootstrap + """
                window.audioSources = [provider];
                try { return await fetchAudioUrl(expression, reading); }
                finally { window.audioSources = []; }
                """, arguments: ["source": formatterScript, "provider": provider,
                                 "expression": word.expression, "reading": word.reading],
                in: nil, contentWorld: .page)
            guard !Task.isCancelled, allowed() else { throw CancellationError() }
            if let url = value as? String, !url.isEmpty { return url }
        }
        return nil
    }

    static func format(entry: [String: Any], styles: [String: String], flags: [String: Bool]) async throws -> [String: String] {
        guard let formatterScript else { throw Failure.formatting }
        let result = try await formatter.callAsyncJavaScript(bootstrap + """
            Object.assign(window, flags, {audioSources: [], needsAudio: false, audioEnableAutoplay: false});
            window.lookupEntries = [entry];
            window.dictionaryStyles = styles;
            try {
                const {expression, reading, frequencies, pitches, rules, matched} = entry;
                const fields = await mineEntry(expression, reading, frequencies, pitches, rules, matched, 0, '');
                fields.selectedDictionary = entry.glossaries[0]?.dictionary || '';
                return fields;
            } finally {
                window.lookupEntries = [];
                window.dictionaryStyles = {};
                // An image in a later meaning preview has no Anki media collector.
                window.useAnkiConnect = window.embedMedia = false;
            }
            """, arguments: ["source": formatterScript, "flags": flags, "entry": entry, "styles": styles],
            in: nil, contentWorld: .page)
        try Task.checkCancellation()
        guard let content = result as? [String: String], content["expression"] == (entry["expression"] as? String),
              content["matched"] == (entry["matched"] as? String) else { throw Failure.formatting }
        return content
    }
}
private extension RubyToken {
    var isKana: Bool { surface.unicodeScalars.allSatisfy { (0x3041...0x3096).contains($0.value) } }
}
