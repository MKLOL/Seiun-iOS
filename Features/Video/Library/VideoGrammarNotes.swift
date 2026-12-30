// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import ViewerCore

/// Episode and manga annotations are private sidecars, matched to the saved Markdown.
/// The larger, content-addressed lesson library can be shared by every episode and volume.
nonisolated struct VideoGrammarNotes: Sendable {
    struct Match: Identifiable, Sendable {
        let id: Int
        let title: String
        let source: String
        let note: String
        let markdown: String
    }

    struct Library: Sendable {
        static let limit = 8 * 1024 * 1024
        static func key(_ digest: String) -> String { "study/grammar/libraries/v1/\(digest)/lessons.json" }

        fileprivate struct Lesson: Decodable, Sendable {
            let id: Int
            let title: String
            let markdown: String
        }
        private struct Payload: Decodable {
            let version: Int
            let lessons: [Lesson]
        }
        fileprivate let lessons: [Int: Lesson]
        fileprivate let digest: String

        init(_ data: Data, digest: String) throws {
            guard data.count <= Self.limit, ContentHash.data(data) == digest else { throw Failure.invalid }
            let payload = try JSONDecoder().decode(Payload.self, from: data)
            guard payload.version == 1, (1...500).contains(payload.lessons.count) else { throw Failure.invalid }
            var byID: [Int: Lesson] = [:]
            for lesson in payload.lessons {
                guard (1...9_999).contains(lesson.id), byID[lesson.id] == nil,
                      valid(lesson.title, limit: 160), valid(lesson.markdown, limit: 48_000),
                      !lesson.markdown.contains("://"), !lesson.markdown.contains("![")
                else { throw Failure.invalid }
                byID[lesson.id] = lesson
            }
            self.digest = digest
            lessons = byID
        }
    }

    struct Episode: Sendable {
        static let limit = 2 * 1024 * 1024
        static func key(_ digest: String) -> String { "study/grammar/video/v1/\(digest)/notes.json" }

        static let mangaPrefix = "study/grammar/manga/v1/"
        static func mangaKey(_ syncID: String) -> String { mangaPrefix + "\(syncID)/notes.json" }

        fileprivate struct Reference: Decodable, Sendable {
            let id: Int
            let note: String
        }
        private struct Payload: Decodable {
            let version: Int
            let japanese: String?
            let translated: String?
            let syncId: String?
            let library: String
            let lines: [String: [Reference]]
        }
        let library: String
        fileprivate let lines: [String: [Reference]]

        init(_ data: Data, japanese: String, translated: String) throws {
            guard PodcastRules.validID(japanese), PodcastRules.validID(translated) else { throw Failure.invalid }
            try self.init(data, japanese: japanese, translated: translated, syncID: nil)
        }

        init(_ data: Data, syncID: String) throws {
            guard StatisticsHistory.validID(syncID) else { throw Failure.invalid }
            try self.init(data, japanese: nil, translated: nil, syncID: syncID)
        }

        private init(_ data: Data, japanese: String?, translated: String?, syncID: String?) throws {
            guard data.count <= Self.limit else { throw Failure.invalid }
            let payload = try JSONDecoder().decode(Payload.self, from: data)
            guard payload.version == 1, PodcastRules.validID(payload.library),
                  payload.japanese == japanese, payload.translated == translated, payload.syncId == syncID,
                  payload.lines.count <= 5_000 else { throw Failure.invalid }
            for (key, refs) in payload.lines {
                guard PodcastRules.validID(key), refs.count <= 3, Set(refs.map(\.id)).count == refs.count,
                      refs.allSatisfy({ (1...9_999).contains($0.id) && valid($0.note, limit: 500) })
                else { throw Failure.invalid }
            }
            library = payload.library
            lines = payload.lines
        }
    }

    enum Failure: Error { case invalid }
    private let episode: Episode
    private let library: Library

    init(_ episode: Episode, library: Library) throws {
        guard episode.library == library.digest,
              episode.lines.values.allSatisfy({ $0.allSatisfy { library.lessons[$0.id] != nil } })
        else { throw Failure.invalid }
        self.episode = episode
        self.library = library
    }

    private static func valid(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && text.utf16.count <= limit && !text.contains("<") && !text.contains(">")
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Match the entire raw study cue, including the word table and existing grammar.
    /// Keep normalization in lockstep with the pack writer and Android.
    static func lineKey(_ translation: String) -> String {
        let ignored = CharacterSet(charactersIn: "\t\n\r \u{3000}")
        let normalized = translation.precomposedStringWithCanonicalMapping.unicodeScalars.filter { !ignored.contains($0) }
        return ContentHash.text(String(normalized))
    }

    @concurrent func matches(translation: String, source: String) async -> [Match] {
        guard let references = episode.lines[Self.lineKey(translation)] else { return [] }
        return references.compactMap { ref in
            guard let lesson = library.lessons[ref.id] else { return nil }
            return Match(id: ref.id, title: lesson.title, source: source, note: ref.note, markdown: lesson.markdown)
        }
    }
}
