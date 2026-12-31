// SPDX-License-Identifier: GPL-3.0-or-later
#if SEIUN_MAC_BUILD
import CHoshiDicts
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
}

@MainActor enum StudyWordLookup {
    /// Re-tokenize only on click. Authored ruby can end part-way through a verb, and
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

    static func word(in text: String, at offset: Int, config: UserConfig,
                     tokens: [RubyToken] = []) async -> StudyWordMatch? {
        let limit = config.scanLength, count = max(16, config.maxResults)
        for start in starts(in: text, at: offset) {
            guard !Task.isCancelled else { return nil }
            guard let tap = VideoSubtitleTap(text: text, offset: start, scanLength: limit) else { continue }
            let snapshot = await LookupEngine.shared.lookupTapAsync(tap.query, maxResults: count,
                scanLength: limit, precedingText: tap.precedingText)
            guard !Task.isCancelled, let first = snapshot.results.first, let word = match(first, tap: tap),
                  tap.endOffset(matched: word.matched) > offset else { continue }
            // A supplied reading can disambiguate two entries with identical spelling.
            // Never substitute an automatically inferred reading for dictionary ranking.
            var position = 0
            for token in tokens {
                if position == start, !token.isAutomaticReading, token.surface == word.matched,
                   let reading = token.reading, !reading.isEmpty,
                   let exact = snapshot.results.lazy.compactMap({ match($0, tap: tap) }).first(where: {
                       $0.matched == word.matched && $0.reading == reading
                   }) { return exact }
                position += token.surface.utf16.count
                if position > start { break }
            }
            return word
        }
        return nil
    }

    static func content(for word: StudyWordMatch, in text: String, config: UserConfig) async throws -> [String: String] {
        try Task.checkCancellation()
        // Do not silently mine a different homophone if dictionaries or ranking changed.
        let limit = max(config.scanLength, word.matched.unicodeScalars.count)
        guard let tap = VideoSubtitleTap(text: text, offset: word.offset, scanLength: limit),
              tap.query.hasPrefix(word.matched) else { throw Failure.wordChanged }
        let snapshot = await LookupEngine.shared.lookupTapAsync(tap.query, maxResults: max(16, config.maxResults),
            scanLength: limit, precedingText: tap.precedingText)
        try Task.checkCancellation()
        guard let hit = snapshot.results.first(where: { match($0, tap: tap) == word }) else { throw Failure.wordChanged }
        var entry = DictionaryEntry.entryDict(from: hit)
        entry["matched"] = word.matched
        return try await format(entry: entry, styles: snapshot.styles, flags: AnkiManager.shared.popupSettings.flags)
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

    /// Reuse a private blank document for the popup's own export formatter. No popup
    /// rendering, playback, URL handlers, network pronunciation or native Anki bridge.
    private static let formatter: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return WKWebView(frame: .zero, configuration: configuration)
    }()

    private static let formatterScript: String? = {
        guard let url = Bundle.main.url(forResource: "furigana", withExtension: "js"),
              let furigana = try? String(contentsOf: url, encoding: .utf8),
              !PopupWebView.popupJs.isEmpty else { return nil }
        return furigana + "\n" + PopupWebView.popupJs
    }()

    static func format(entry: [String: Any], styles: [String: String], flags: [String: Bool]) async throws -> [String: String] {
        guard let formatterScript else { throw Failure.formatting }
        let result = try await formatter.callAsyncJavaScript("""
            if (typeof mineEntry !== 'function') {
                const script = document.createElement('script');
                script.textContent = source;
                document.head.appendChild(script);
                window.webkit = {messageHandlers: {mineEntry: {postMessage: content => content}}};
            }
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
#endif
