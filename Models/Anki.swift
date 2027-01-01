//
//  Anki.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import ViewerCore

struct AnkiResponse: Decodable {
    let profiles: [NameItem]
    let decks: [NameItem]
    let notetypes: [NoteTypeItem]
    
    struct NameItem: Decodable { let name: String }
    struct NoteTypeItem: Decodable {
        let name: String
        let fields: [NameItem]
    }
}

struct AnkiNoteType: Codable, Hashable, Identifiable {
    var id: String { name }
    let name: String
    let fields: [String]
}

struct AnkiConfig: Codable {
    let selectedDeck: String?
    let selectedNoteType: String?
    let allowDupes: Bool
    let compactGlossaries: Bool?
    let embedMedia: Bool?
    let fieldMappings: [String: String]
    var tags: String?
    let availableDecks: [String]
    let availableNoteTypes: [AnkiNoteType]
    let useAnkiConnect: Bool?
    let ankiConnectConfig: AnkiConnectConfig?
    var mappingHistory: AnkiMappingHistory?
}

/// An empty dictionary is a saved choice. The active model keeps using the original settings key.
struct AnkiMappingHistory: Codable {
    var inactive: [String: [String: String]] = [:]
    var automatic = false
    var needsModelSelection = false
    var missingDeck: String?

    /// Older settings kept templates for several models in one dictionary.
    /// Recover hidden templates without copying the active model into a new one.
    static func legacy(_ config: AnkiConfig) -> Self {
        var history = Self()
        guard let active = config.availableNoteTypes.first(where: { $0.name == config.selectedNoteType }) else {
            return history
        }
        for model in config.availableNoteTypes where model.name != active.name {
            let matching = config.fieldMappings.filter { model.fields.contains($0.key) }
            // A cloned model (e.g. Lapis with extra translation fields) may
            // share every configured field, including intentionally blank ones.
            let shared = Set(active.fields).intersection(model.fields).count
            let variant = shared >= 2 && shared == min(active.fields.count, model.fields.count)
            if variant || matching.keys.contains(where: { !active.fields.contains($0) }) {
                history.inactive[model.name] = matching
            }
        }
        return history
    }
}

enum DuplicateScope: String, Codable, CaseIterable {
    case collection
    case deck
    case deckroot
}

struct AnkiConnectConfig: Codable {
    var url: String?
    var timeout: Int
    var duplicateScope: DuplicateScope
    var checkAllModels: Bool? = false
    var forceSync: Bool
}

struct MiningContext {
    let sentence: String
    let documentTitle: String?
    let coverURL: URL?
    var sasayakiAudioData: Data? = nil
    var video: VideoAnkiFields? = nil
    var requiresStudyMedia = false
    /// The reviewed occurrence, in UTF-16. Ordinary dictionary cards still match the full sentence.
    var studyRange: NSRange? = nil

    /// Anki fields are HTML. In a book, on a page or in a subtitle, `<` and `&` are only characters.
    static func highlighted(_ matched: String?, in sentence: String, at range: NSRange? = nil) -> String {
        guard let matched, !matched.isEmpty else { return Furigana.escape(sentence) }
        if let range {
            guard range.location >= 0, range.length > 0,
                  range.location <= sentence.utf16.count, range.length <= sentence.utf16.count - range.location,
                  let span = Range(range, in: sentence), sentence[span] == matched else {
                return Furigana.escape(sentence)
            }
            return Furigana.escape(String(sentence[..<span.lowerBound]))
                + "<b>\(Furigana.escape(String(sentence[span])))</b>"
                + Furigana.escape(String(sentence[span.upperBound...]))
        }
        return sentence.components(separatedBy: matched).map(Furigana.escape)
            .joined(separator: "<b>\(Furigana.escape(matched))</b>")
    }
}

/// What became of a word sent to Anki.
struct MinedCard {
    /// Opening AnkiMobile hands off a draft. Only the callback confirms the save.
    enum Status { case unconfirmed, pending, added }
    var status: Status = .unconfirmed
    var added: Bool { status == .added }
    /// The card asks for a sound that it went to Anki without.
    var lacksAudio = false
    /// A requested video frame failed before the note was sent. The user can retry.
    var pictureFailed = false
    var studySubmissionUncertain = false
    /// Upload failed while this exact export was current, before addNote.
    var studyMediaFailed = false
}

struct DictionaryMedia: Decodable {
    let dictionary: String
    let path: String
    let filename: String
}

enum Handlebars: String, CaseIterable {
    case expression = "{expression}"
    case reading = "{reading}"
    case furiganaPlain = "{furigana-plain}"
    case audio = "{audio}"
    case glossary = "{glossary}"
    case glossaryFirst = "{glossary-first}"
    case selectedGlossary = "{selected-glossary}"
    case popupSelectionText = "{popup-selection-text}"
    case sentence = "{sentence}"
    case sentenceFurigana = "{sentence-furigana}"
    case sentenceTranslation = "{sentence-translation}"
    case frequencies = "{frequencies}"
    case frequencyHarmonicRank = "{frequency-harmonic-rank}"
    case pitchPositions = "{pitch-accent-positions}"
    case pitchCategories = "{pitch-accent-categories}"
    case documentTitle = "{document-title}"
    case bookCover = "{book-cover}"
    case videoScreenshot = "{video-screenshot}"
    case sasayakiAudio = "{sasayaki-audio}"
    
    static let singleGlossaryPrefix = "{single-glossary-"
}
