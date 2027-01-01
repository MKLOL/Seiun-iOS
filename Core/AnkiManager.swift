//
//  AnkiManager.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import AVFAudio
import Foundation
import SQLite3
import libzstd
import UIKit
import ZipArchive

@Observable
@MainActor
class AnkiManager {
    static let shared = AnkiManager()
    
    var selectedDeck: String?
    var selectedNoteType: String?
    var fieldMappings: [String: String] = [:]
    var mappingHistory = AnkiMappingHistory()
    var tags: String = ""
    
    var availableDecks: [String] = []
    var availableNoteTypes: [AnkiNoteType] = []
    
    var allowDupes: Bool = false
    var compactGlossaries: Bool = false
    var embedMedia: Bool = false
    
    var errorMessage: String?
    
    // The existing on-disk backup belongs to AnkiMobile. Desktop collections
    // can change on reconnect, so remember their hits only for this endpoint.
    // A backup may replace words without changing the count. This isn't a
    // destination change and mustn't invalidate a draft already being saved.
    private(set) var mobileWordRevision = 0
    private var mobileWords: Set<String> = [] {
        didSet { mobileWordRevision &+= 1 }
    }
    private var connectWords: Set<String> = []
    var savedWords: Set<String> {
        get { useAnkiConnect ? connectWords : mobileWords }
        set {
            if useAnkiConnect { connectWords = newValue }
            else { mobileWords = newValue }
        }
    }
    private(set) var isImportingBackup = false
    @ObservationIgnored private var wordsAddedDuringImport: Set<String> = []
    
    var isConnected: Bool {
        if useAnkiConnect {
            isAnkiConnectReachable
        }
        else {
            !availableDecks.isEmpty
        }
    }
    
    static let runsOnMac = ProcessInfo.processInfo.isiOSAppOnMac || ProcessInfo.processInfo.isMacCatalystApp
    static let localAddress = "http://127.0.0.1:8765/"
    var offersLocalSetup: Bool {
        Self.runsOnMac && Self.canOfferLocalAddress(ankiConnectConfig?.url)
    }

    static func canOfferLocalAddress(_ address: String?) -> Bool {
        let address = address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return address.isEmpty || address == localAddress || address + "/" == localAddress
    }

    var firstField: String? {
        availableNoteTypes.first(where: { $0.name == selectedNoteType })?.fields.first
    }

    var canAddNotes: Bool {
        (!useAnkiConnect || isAnkiConnectReachable) && hasCardDestination
    }

    /// A saved word-only choice stays usable, even when its model has other fields.
    var shouldSuggestAnswer: Bool {
        guard let fields = availableNoteTypes.first(where: { $0.name == selectedNoteType })?.fields,
              fields.count > 1, let first = fields.first,
              (fieldMappings[first] ?? suggestedFields[first]) == Handlebars.expression.rawValue else { return false }
        return !fields.dropFirst().contains { AnkiFieldMapper.isAnswerTemplate(fieldMappings[$0] ?? "") }
    }

    private var hasCardDestination: Bool {
        guard selectedDeck != nil, selectedNoteType != nil else { return false }
        // Old configurations may not have the model catalog yet.
        guard !availableNoteTypes.isEmpty else { return true }
        guard let firstField else { return false }
        return !(fieldMappings[firstField]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// A popup can check a previously verified connection. A check never sends or retries a card.
    var canReconnectFromPopup: Bool {
        guard useAnkiConnect, !isAnkiConnectReachable, !isConnecting, hasCardDestination,
              let confirmedAddress, !confirmedAddress.isEmpty else { return false }
        return ankiConnectConfig?.url == confirmedAddress
    }

    func reconnectFromPopup() async {
        guard canReconnectFromPopup else { return }
        await fetchAnkiConnect()
    }

    /// A duplicate result and pending media preparation belong to a specific card destination.
    /// Only flags and an opaque revision are exposed to the dictionary page.
    struct PopupSettings: Equatable {
        let endpoint: UUID
        let deck, noteType, firstField: String?
        let fields: [String: String]
        let scope: DuplicateScope?
        let allModels: Bool
        let flags: [String: Bool]
    }

    var popupSettings: PopupSettings {
        PopupSettings(endpoint: endpointID, deck: selectedDeck, noteType: selectedNoteType, firstField: firstField,
                      fields: fieldMappings, scope: ankiConnectConfig?.duplicateScope,
                      allModels: ankiConnectConfig?.checkAllModels == true,
                      flags: ["canMine": canAddNotes, "useAnkiConnect": useAnkiConnect,
                              "canReconnectAnki": canReconnectFromPopup, "connectingAnki": isConnecting,
                              "needsAudio": needsAudio, "allowDupes": allowDupes, "embedMedia": embedMedia,
                              "compactGlossariesAnki": compactGlossaries])
    }

    /// Switching models hides fields without discarding their templates. Only the chosen
    /// model's fields may trigger requests for media or be sent to Anki.
    private func mappings(for noteType: String?) -> [String: String] {
        guard !availableNoteTypes.isEmpty else { return fieldMappings }
        guard let model = availableNoteTypes.first(where: { $0.name == noteType }) else { return [:] }
        var active = fieldMappings.filter { model.fields.contains($0.key) }
        // Older installations already have this exact Basic template. Use the
        // audio-enabled default without rewriting anyone's customized fields.
        if useAnkiConnect, model.name == "Basic", model.fields == ["Front", "Back"],
           active == Self.textBasic {
            active = Self.audioBasic
        }
        return active
    }

    private func cardMappings(for noteType: String, context: MiningContext) -> [String: String] {
        guard let video = context.video else { return mappings(for: noteType) }
        let templates = videoTemplates(for: noteType)
        guard let model = availableNoteTypes.first(where: { $0.name == noteType }) else { return templates }
        return video.mappings(templates, model: model)
    }

    /// Only a plain expression in the first field establishes a match in the local duplicate cache.
    /// Decide this before sending the note. Settings can change while either client saves it.
    private func expressionToCache(_ expression: String?, noteType: String, mappings: [String: String]) -> String? {
        guard let expression, !expression.isEmpty,
              let first = availableNoteTypes.first(where: { $0.name == noteType })?.fields.first,
              mappings[first] == Handlebars.expression.rawValue else { return nil }
        return expression
    }

    /// Apply defaults to this video card only. AnkiConnect accepts an image beside
    /// other content. AnkiMobile downloads a JPEG only from a dedicated field.
    private func videoTemplates(for noteType: String?) -> [String: String] {
        var templates = mappings(for: noteType)
        guard useAnkiConnect, let model = availableNoteTypes.first(where: { $0.name == noteType }) else {
            return templates
        }
        if model.name == "Basic", model.fields == ["Front", "Back"], templates == Self.audioBasic {
            templates["Back"]?.append("<br>\(Handlebars.videoScreenshot.rawValue)")
        } else if model == Self.audioNote, templates == Self.audioFields {
            templates["Sentence"]?.append("<br>\(Handlebars.videoScreenshot.rawValue)")
        }
        return templates
    }

    private static let textBasic = ["Front": "{expression}", "Back": "{reading}<br>{glossary}"]
    private static let audioBasic = ["Front": "{expression}", "Back": "{reading}<br>{glossary}{audio}{sasayaki-audio}"]
    static let audioNote = AnkiNoteType(name: "Seiun Audio", fields: ["Word", "Reading", "Meaning", "Sentence", "Word Audio", "Sentence Audio"])
    static let audioFields = ["Word": "{expression}", "Reading": "{reading}", "Meaning": "{glossary}",
                              "Sentence": "{sentence}", "Word Audio": "{audio}", "Sentence Audio": "{sasayaki-audio}"]

    var hasAudioNote: Bool { availableNoteTypes.contains(Self.audioNote) }

    func useAudioNote() {
        guard hasAudioNote else { return }
        selectModel(Self.audioNote.name)
    }

    var needsAudio: Bool {
        mappings(for: selectedNoteType).values.contains { $0.contains(Handlebars.audio.rawValue) }
    }

    var needsSasayakiAudio: Bool {
        mappings(for: selectedNoteType).values.contains { $0.contains(Handlebars.sasayakiAudio.rawValue) }
    }

    // Existing Lapis mappings use the same Picture field for book covers and video frames.
    private static let videoMarkers = [Handlebars.bookCover.rawValue, Handlebars.videoScreenshot.rawValue]

    var needsVideoPicture: Bool {
        videoTemplates(for: selectedNoteType).values.contains { template in
            if useAnkiConnect { return Self.videoMarkers.contains { template.contains($0) } }
            return Self.videoMarkers.contains(template.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func needsSeparatePictureField(_ field: String) -> Bool {
        guard !useAnkiConnect, let template = fieldMappings[field] else { return false }
        return Self.videoMarkers.contains { template.contains($0) }
            && !Self.videoMarkers.contains(template.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Handlebars for sounds as this app fills them in. Templates may already have Anki's own tag around them.
    private static func untaggedSounds(_ template: String) -> String {
        [Handlebars.audio.rawValue, Handlebars.sasayakiAudio.rawValue].reduce(template) {
            $0.replacingOccurrences(of: "[sound:\($1)]", with: $1)
        }
    }

    /// AnkiMobile and the desktop add-on can use unrelated collections, even
    /// when a model has the same name in both. Keep manual edits with the model.
    struct Destination: Codable {
        var deck: String?
        var model: String?
        var mappings: [String: String] = [:]
        var history = AnkiMappingHistory()
        var decks: [String] = []
        var models: [AnkiNoteType] = []
    }

    var destination: Destination {
        get {
            Destination(deck: selectedDeck, model: selectedNoteType, mappings: fieldMappings,
                        history: mappingHistory, decks: availableDecks, models: availableNoteTypes)
        }
        set {
            selectedDeck = newValue.deck
            selectedNoteType = newValue.model
            fieldMappings = newValue.mappings
            mappingHistory = newValue.history
            availableDecks = newValue.decks
            availableNoteTypes = newValue.models
        }
    }

    private var otherDestination: Destination?
    var useAnkiConnect: Bool = false {
        didSet {
            guard oldValue != useAnkiConnect else { return }
            resetConnection()
            errorMessage = nil
            let previous = destination
            // First desktop setup can reconcile existing templates after a
            // successful fetch. Mobile has no reachability gate, so it must
            // start empty unless its own destination was previously saved.
            destination = otherDestination ?? (useAnkiConnect ? previous : Destination())
            otherDestination = previous
        }
    }
    var ankiConnectConfig: AnkiConnectConfig? = AnkiConnectConfig(url: nil, timeout: 10, duplicateScope: .collection, forceSync: false) {
        didSet { if oldValue?.url != ankiConnectConfig?.url { resetConnection() } }
    }
    var isAnkiConnectReachable = false
    private(set) var isConnecting = false
    private(set) var connectionMessage: String?
    private var endpointID = UUID()
    @ObservationIgnored private var latestNoteRequest: UUID?
    private var confirmedAddress: String?

    private func resetConnection() {
        endpointID = UUID()
        connectWords.removeAll()
        isConnecting = false
        isAnkiConnectReachable = false
        connectionMessage = nil
    }

    private static let scheme = "seiun://"
    private static let fetchCallback = scheme + "ankiFetch"
    private static let successCallback = scheme + "ankiSuccess"
    static let mobileDraftSaved = Notification.Name("seiun.ankiMobileDraftSaved")
    
    private static let pasteboardType = "net.ankimobile.json"
    private static let infoCallback = "anki://x-callback-url/infoForAdding"
    private static let addNoteCallback = "anki://x-callback-url/addnote"
    
    private static let ankiConfig = "anki_config.json"
    private static let ankiWords = "anki_words.json"
    
    private static let handlebarRegex = /\{.*?\}/
    
    private init() {
        load()
        loadWords()
        if useAnkiConnect, ankiConnectConfig?.url != nil {
            Task { await pingAnkiConnect() }
        }
    }
    
    func requestInfo() {
        guard !useAnkiConnect else { return }
        var urlComponents = URLComponents(string: Self.infoCallback)
        urlComponents?.queryItems = [
            URLQueryItem(name: "x-success", value: Self.fetchCallback)
        ]
        
        if let url = urlComponents?.url {
            open(url)
        }
    }

    private func open(_ url: URL) {
        let id = endpointID
        UIApplication.shared.open(url) { [weak self] opened in
            guard self?.endpointID == id else { return }
            if !opened { self?.errorMessage = "AnkiMobile is not installed. Get it from the App Store, or connect to Anki on a computer in Settings → Advanced → AnkiConnect." }
        }
    }
    
    func connectOnThisMac() async {
        guard offersLocalSetup else { return }
        useAnkiConnect = true
        await fetchAnkiConnect(address: Self.localAddress)
    }

    func pingAnkiConnect() async {
        // A saved endpoint may now point to a different open Anki profile.
        await fetchAnkiConnect()
    }

    private static func connectionError(_ error: Error) -> String {
        if error is URLError {
            return "Couldn’t reach Anki. Keep Anki open with your profile selected, check the AnkiConnect add-on and verify the address."
        }
        return error.localizedDescription
    }

    func fetch(retryCount: Int = 0) {
        guard !useAnkiConnect else { return }
        let id = endpointID
        let delay = 0.8
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard self.endpointID == id else { return }
            self.performFetch(retryCount: retryCount)
        }
    }
    
    private func performFetch(retryCount: Int) {
        guard let data = UIPasteboard.general.data(forPasteboardType: Self.pasteboardType),
              !data.isEmpty else {
            if retryCount < 3 {
                fetch(retryCount: retryCount + 1)
                return
            }
            errorMessage = "No data received from Anki. Please try again."
            return
        }
        UIPasteboard.general.setData(Data(), forPasteboardType: Self.pasteboardType)
        
        guard let response = try? JSONDecoder().decode(AnkiResponse.self, from: data) else {
            let rawString = String(data: data, encoding: .utf8) ?? "Unable to read data"
            errorMessage = "Failed to decode Anki response:\n\n\(rawString)"
            return
        }
        let decks = response.decks.map(\.name)
        let noteTypes = response.notetypes.map { AnkiNoteType(name: $0.name, fields: $0.fields.map(\.name)) }
        guard Self.isValidCatalog(decks, noteTypes) else {
            errorMessage = AnkiConnectResponse.Failure.missingOptions.localizedDescription
            return
        }
        errorMessage = nil
        applyFetchedOptions(decks: decks, noteTypes: noteTypes)
        save()
    }
    
    func fetchAnkiConnect() async {
        await fetchAnkiConnect(address: nil)
    }

    /// The proposed address is local to this operation. No card, duplicate check
    /// or unrelated settings save can use it until the full catalog succeeds.
    func fetchAnkiConnect(address: String?) async {
        guard useAnkiConnect, !isConnecting else { return }
        resetConnection()
        isConnecting = true
        let id = endpointID
        defer { if id == endpointID { isConnecting = false } }
        do {
            let endpoint = try currentEndpoint(address: address)
            let version = try await ankiConnectRequest(endpoint, action: "version")
            try AnkiConnectResponse.requireVersionSix(version)
            let catalog = try await loadOptions(from: endpoint)
            guard id == endpointID, !Task.isCancelled else { return }
            var config = ankiConnectConfig ?? AnkiConnectConfig(url: nil, timeout: 10, duplicateScope: .collection, forceSync: false)
            config.url = endpoint.url.absoluteString
            configForPersistence = config
            applyFetchedOptions(decks: catalog.decks, noteTypes: catalog.noteTypes)
            isAnkiConnectReachable = true
            save()
        } catch {
            guard id == endpointID else { return }
            connectionMessage = Self.connectionError(error)
        }
    }

    private func loadOptions(from endpoint: Endpoint) async throws -> (decks: [String], noteTypes: [AnkiNoteType]) {
        guard let decks = try await ankiConnectRequest(endpoint, action: "deckNames") as? [String],
              let models = try await ankiConnectRequest(endpoint, action: "modelNames") as? [String],
              !decks.isEmpty, !models.isEmpty else { throw AnkiConnectResponse.Failure.missingOptions }
        var noteTypes: [AnkiNoteType] = []
        for model in models {
            guard let fields = try await ankiConnectRequest(endpoint, action: "modelFieldNames", params: ["modelName": model]) as? [String],
                  !fields.isEmpty else { throw AnkiConnectResponse.Failure.missingOptions }
            noteTypes.append(AnkiNoteType(name: model, fields: fields))
        }
        guard Self.isValidCatalog(decks, noteTypes) else { throw AnkiConnectResponse.Failure.missingOptions }
        return (decks, noteTypes)
    }

    /// A partial response must never remove a working template.
    static func isValidCatalog(_ decks: [String], _ noteTypes: [AnkiNoteType]) -> Bool {
        func valid(_ names: [String]) -> Bool {
            !names.isEmpty && names.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                && Set(names).count == names.count
        }
        return valid(decks) && valid(noteTypes.map(\.name)) && noteTypes.allSatisfy { valid($0.fields) }
    }

    /// Keep the current selection and only discard mappings to fields that disappeared.
    static func reconciledOptions(decks: [String], noteTypes: [AnkiNoteType], selectedDeck: String?,
                                  selectedNoteType: String?, mappings: [String: String])
        -> (deck: String?, model: String?, mappings: [String: String]) {
        let deck = selectedDeck.flatMap { decks.contains($0) ? $0 : nil }
            ?? decks.first(where: { $0.caseInsensitiveCompare("Default") != .orderedSame }) ?? decks.first
        let basic = noteTypes.first { $0.name == "Basic" && $0.fields == ["Front", "Back"] }
        let audio = noteTypes.first(where: { $0 == Self.audioNote })
        let preferred = AnkiFieldMapper.preferredModel(deck, modelNames: noteTypes.map(\.name))
        let model = noteTypes.first(where: { $0.name == selectedNoteType })
            ?? noteTypes.first(where: { $0.name == preferred }) ?? audio ?? basic ?? noteTypes.first
        var kept = model?.name == selectedNoteType ? mappings.filter { model?.fields.contains($0.key) == true } : [:]
        if selectedNoteType == nil, let model {
            kept = mappings.isEmpty ? AnkiFieldMapper.automaticMappings(model.name, fields: model.fields)
                : mappings.filter { model.fields.contains($0.key) }
        }
        return (deck, model?.name, kept)
    }

    func applyFetchedOptions(decks: [String], noteTypes: [AnkiNoteType]) {
        guard Self.isValidCatalog(decks, noteTypes) else { return }
        let result = Self.reconciledOptions(decks: decks, noteTypes: noteTypes, selectedDeck: selectedDeck,
                                            selectedNoteType: selectedNoteType, mappings: fieldMappings)
        availableDecks = decks
        // A renamed deck or a profile switch must not redirect cards to a
        // different deck. Keep this pending choice across refresh and relaunch.
        if let selectedDeck, !decks.contains(selectedDeck) {
            mappingHistory.missingDeck = selectedDeck
        }
        selectedDeck = mappingHistory.missingDeck == nil ? result.deck : nil
        // A different profile can omit a model. Don't activate an archived
        // configuration for another model until the user chooses it.
        if mappingHistory.needsModelSelection || (selectedNoteType != nil && selectedNoteType != result.model) {
            switchModel(to: nil, defaults: [:], automatic: false, catalog: noteTypes)
            mappingHistory.needsModelSelection = true
        } else {
            let automatic = selectedNoteType == result.model ? mappingHistory.automatic
                : selectedNoteType == nil && fieldMappings.isEmpty
            switchModel(to: result.model, defaults: result.mappings, automatic: automatic, catalog: noteTypes)
        }
    }

    private func switchModel(to name: String?, defaults: [String: String], automatic: Bool,
                             catalog: [AnkiNoteType]? = nil) {
        // Another profile can have a smaller model with the same name. For the
        // active model, inactive contains only fields absent from this catalog.
        // Replace all previously visible values, including intentional removals.
        if let old = selectedNoteType {
            var saved = mappingHistory.inactive[old] ?? [:]
            if let previous = availableNoteTypes.first(where: { $0.name == old }) {
                for key in previous.fields { saved[key] = fieldMappings[key] }
            } else {
                saved.merge(fieldMappings) { _, active in active }
            }
            mappingHistory.inactive[old] = saved
        }
        if let catalog { availableNoteTypes = catalog }
        selectedNoteType = name
        if let model = availableNoteTypes.first(where: { $0.name == name }),
           let saved = mappingHistory.inactive.removeValue(forKey: model.name) {
            fieldMappings = saved.filter { model.fields.contains($0.key) }
            let hidden = saved.filter { !model.fields.contains($0.key) }
            if !hidden.isEmpty { mappingHistory.inactive[model.name] = hidden }
        } else {
            fieldMappings = defaults
        }
        mappingHistory.automatic = automatic
        mappingHistory.needsModelSelection = false
    }

    var suggestedModel: String? {
        let name = AnkiFieldMapper.preferredModel(selectedDeck, modelNames: availableNoteTypes.map(\.name))
        return name != selectedNoteType ? name : nil
    }

    func selectDeck(_ deck: String?) {
        guard let deck, availableDecks.contains(deck) else { return }
        mappingHistory.missingDeck = nil
        selectedDeck = deck
        if !mappingHistory.needsModelSelection, (selectedNoteType == nil || mappingHistory.automatic),
           let suggestedModel,
           let model = availableNoteTypes.first(where: { $0.name == suggestedModel }) {
            switchModel(to: model.name, defaults: AnkiFieldMapper.automaticMappings(model.name, fields: model.fields),
                        automatic: true)
        }
        save()
    }

    func selectModel(_ name: String?) {
        guard let model = availableNoteTypes.first(where: { $0.name == name }) else { return }
        if model.name != selectedNoteType {
            switchModel(to: model.name, defaults: AnkiFieldMapper.automaticMappings(model.name, fields: model.fields),
                        automatic: false)
        }
        mappingHistory.automatic = false
        save()
    }

    var suggestedFields: [String: String] {
        guard let model = availableNoteTypes.first(where: { $0.name == selectedNoteType }) else { return [:] }
        return AnkiFieldMapper.defaultMappings(model.name, fields: model.fields).filter {
            fieldMappings[$0.key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        }
    }

    func fillEmptyFields() {
        let suggestions = suggestedFields
        guard !suggestions.isEmpty else { return }
        fieldMappings.merge(suggestions) { _, new in new }
        mappingHistory.automatic = false
        save()
    }

    func editField(_ field: String, value: String) {
        mappingHistory.automatic = false
        fieldMappings[field] = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }

    func addNote(content: [String: String], context: MiningContext,
                 isSourceCurrent: @MainActor () -> Bool = { true },
                 openAnkiMobile: @MainActor (URL) async -> Bool = { await UIApplication.shared.open($0) }) async -> MinedCard {
        // A successful AnkiMobile URL handoff opens a single editable draft.
        // A batch needs a confirmed result for each note, never a draft.
        guard !context.requiresStudyMedia || useAnkiConnect,
              canAddNotes, let deck = selectedDeck,
              let noteType = selectedNoteType else {
            return MinedCard()
        }
        
        if let video = context.video, needsVideoPicture, video.picture?.isEmpty != false {
            return MinedCard(pictureFailed: true)
        }
        if useAnkiConnect {
            guard isSourceCurrent() else { return MinedCard() }
            return await addNoteAnkiConnect(content: content, context: context, deck: deck, noteType: noteType,
                                            isSourceCurrent: isSourceCurrent)
        }

        let id = endpointID
        let fields = mappings(for: noteType)
        var content = content
        let server = LocalFileServer.shared
        var serving = false
        if hasStandaloneField(.audio) {
            // Fetch before the handoff. A stale provider URL would otherwise
            // be passed on as a successful recording with no chance to retry.
            let audio = await Self.wordRecording(content)
            content["audio"] = audio.map { server.serveSound($0.data, extension: $0.fileExtension) }
            serving = audio != nil
        }
        guard !Task.isCancelled, id == endpointID, !useAnkiConnect, selectedDeck == deck, selectedNoteType == noteType,
              fields == mappings(for: noteType) else { return MinedCard() }
        let sentence = context.sasayakiAudioData != nil
        let lacksAudio = ankiMobileLacksAudio(wordLink: content["audio"], hasSentence: sentence)
        // Rendering the fields synchronously registers sentence and cover URLs.
        // A missing cover creates no URL and must not block a text-only card.
        let previousMedia = server.latestMediaPath
        guard let url = ankiMobileURL(content: content, context: context, deck: deck, noteType: noteType) else { return MinedCard() }
        if serving || server.latestMediaPath != previousMedia {
            guard await server.waitForMediaServer() else { return MinedCard() }
        }
        guard !Task.isCancelled, id == endpointID, !useAnkiConnect, selectedDeck == deck, selectedNoteType == noteType,
              fields == mappings(for: noteType),
              await openAnkiMobile(url) else { return MinedCard() }
        return MinedCard(status: .pending, lacksAudio: lacksAudio)
    }

    private func hasStandaloneField(_ placeholder: Handlebars) -> Bool {
        mappings(for: selectedNoteType).values.contains {
            Self.untaggedSounds($0).trimmingCharacters(in: .whitespacesAndNewlines) == placeholder.rawValue
        }
    }

    func ankiMobileLacksAudio(wordLink: String?, hasSentence: Bool) -> Bool {
        (needsAudio && ((wordLink ?? "").isEmpty || !hasStandaloneField(.audio)))
            || (needsSasayakiAudio && hasSentence && !hasStandaloneField(.sasayakiAudio))
    }

    var hasUnsupportedMobileAudioMapping: Bool {
        !useAnkiConnect && ((needsAudio && !hasStandaloneField(.audio))
            || (needsSasayakiAudio && !hasStandaloneField(.sasayakiAudio)))
    }

    /// AnkiMobile downloads a sound only when its link is the whole field and ends in the extension of an
    /// audio file. For any other address its documentation suggests an unused argument with the extension.
    static func ankiMobileAudioLink(_ link: String) -> String {
        guard !link.isEmpty, !audioExtensions.contains(where: { link.lowercased().hasSuffix("." + $0) }) else { return link }
        return link + (link.contains("?") ? "&" : "?") + "ext=." + audioExtension(URL(string: link), mimeType: nil)
    }

    private static let audioExtensions: Set = ["mp3", "m4a", "aac", "ogg", "oga", "opus", "wav", "flac"]

    /// The extension Anki players choose a decoder by. Word recordings are MP3 unless the server says otherwise.
    private static func audioExtension(_ url: URL?, mimeType: String?) -> String {
        if let known = url?.pathExtension.lowercased(), audioExtensions.contains(known) { return known }
        switch mimeType?.lowercased() {
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/aac": return "aac"
        case "audio/ogg", "application/ogg": return "ogg"
        case "audio/opus": return "opus"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "audio/flac", "audio/x-flac": return "flac"
        default: return "mp3"
        }
    }

    func ankiMobileURL(content: [String: String], context: MiningContext, deck: String, noteType: String) -> URL? {
        let singleGlossaries: [String: String]
        if let json = content["singleGlossaries"],
           let data = json.data(using: .utf8),
           let parsed = try? JSONDecoder().decode([String: String].self, from: data) {
            singleGlossaries = parsed
        } else {
            singleGlossaries = [:]
        }
        
        var urlComponents = URLComponents(string: Self.addNoteCallback)
        var queryItems = [
            URLQueryItem(name: "deck", value: deck),
            URLQueryItem(name: "type", value: noteType)
        ]
        
        var dictionaryMedia: [String: String] = [:]
        if embedMedia {
            if let json = content["dictionaryMedia"] {
                let dictMedia = (try? JSONDecoder().decode([DictionaryMedia].self, from: Data(json.utf8))) ?? []
                for media in dictMedia {
                    let mediaData = LookupEngine.shared.getMediaFile(dictName: media.dictionary, mediaPath: media.path)
                    let mimeType = mimeType(for: media.path)
                    dictionaryMedia[media.filename] = "data:\(mimeType);base64,\(mediaData.base64EncodedString())"
                }
            }
        }
        
        let fieldsToExport = cardMappings(for: noteType, context: context)
        for (field, mapping) in fieldsToExport {
            let fieldContent = Self.untaggedSounds(mapping)
            var template = fieldContent.trimmingCharacters(in: .whitespacesAndNewlines)
            if template != Handlebars.audio.rawValue, template != Handlebars.sasayakiAudio.rawValue,
               !Self.videoMarkers.contains(template) {
                // AnkiMobile only downloads a local media URL when it occupies the whole field.
                template = fieldContent
                    .replacingOccurrences(of: Handlebars.audio.rawValue, with: "")
                    .replacingOccurrences(of: Handlebars.sasayakiAudio.rawValue, with: "")
                for marker in Self.videoMarkers { template = template.replacingOccurrences(of: marker, with: "") }
            }
            var value = template.replacing(Self.handlebarRegex) { match in
                return handlebarToValue(handlebar: String(match.0), context: context, content: content, singleGlossaries: singleGlossaries)
            }
            if !value.isEmpty {
                if embedMedia {
                    for (filename, data) in dictionaryMedia {
                        value = value.replacingOccurrences(of: filename, with: data)
                    }
                }
                queryItems.append(URLQueryItem(name: "fld" + field, value: value))
            }
        }
        
        if !tags.isEmpty {
            queryItems.append(URLQueryItem(name: "tags", value: tags))
        }
        
        if allowDupes {
            queryItems.append(URLQueryItem(name: "dupes", value: "1"))
        }
        
        var successComponents = URLComponents(string: Self.successCallback)
        var successItems: [URLQueryItem] = []
        if let expression = expressionToCache(content["expression"], noteType: noteType, mappings: fieldsToExport) {
            successItems.append(URLQueryItem(name: "expression", value: expression))
        }
        if let draft = content["mobileDraft"], !draft.isEmpty {
            successItems.append(URLQueryItem(name: "draft", value: draft))
        }
        if !successItems.isEmpty { successComponents?.queryItems = successItems }
        let successURL = successComponents?.url?.absoluteString ?? Self.successCallback
        queryItems.append(URLQueryItem(name: "x-success", value: successURL))
        
        urlComponents?.queryItems = queryItems
        return urlComponents?.url
    }

    /// Keep a real recording when available. Render missing words on-device,
    /// using exactly the dictionary sense the reader chose.
    static func wordRecording(_ content: [String: String]) async -> (data: Data, fileExtension: String)? {
        if let recording = await downloadWordAudio(content["audio"]), await playable(recording.data) { return recording }
        guard !Task.isCancelled, let word = content["expression"],
              let bytes = await JapanesePronunciation.recording(expression: word, reading: content["reading"]) else { return nil }
        return (bytes, "m4a")
    }

    /// HTTP success and an audio MIME type alone do not guarantee a playable file.
    @concurrent private static func playable(_ data: Data) async -> Bool {
        guard !Task.isCancelled, let audio = try? AVAudioPlayer(data: data) else { return false }
        return audio.duration.isFinite && audio.duration > 0
    }

    /// The recording at a link from an audio source, or nil when there is none.
    private static func downloadWordAudio(_ link: String?) async -> (data: Data, fileExtension: String)? {
        guard let link, let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()),
              let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 5)),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              (32...8_388_608).contains(data.count) else { return nil }
        // Some servers answer a missing word with a page instead of an error, and some call a recording text.
        let type = http.mimeType?.lowercased() ?? ""
        guard type != "text/html", type != "application/json",
              !type.hasPrefix("text/") || String(data: data, encoding: .utf8) == nil else { return nil }
        return (data, audioExtension(url, mimeType: type))
    }

    /// Puts a recording in Anki's media folder. Returns the text that plays it on a card, or nil when Anki
    /// refuses the file. Throws when Anki can't be reached, because then it won't take the card either.
    private func storeSound(_ data: Data, at endpoint: Endpoint, filename: String) async throws -> String? {
        do {
            let stored = try await ankiConnectRequest(endpoint, action: "storeMediaFile", params: [
                "filename": filename, "data": data.base64EncodedString()
            ]) as? String
            return stored.flatMap { $0.isEmpty ? nil : "[sound:\($0)]" }
        } catch let error as URLError {
            throw error
        } catch {
            return nil
        }
    }
    
    private func addNoteAnkiConnect(content: [String: String], context: MiningContext, deck: String, noteType: String,
                                   isSourceCurrent: @MainActor () -> Bool) async -> MinedCard {
        let singleGlossaries: [String: String]
        if let json = content["singleGlossaries"],
           let data = json.data(using: .utf8),
           let parsed = try? JSONDecoder().decode([String: String].self, from: data) {
            singleGlossaries = parsed
        } else {
            singleGlossaries = [:]
        }
        
        // Capture the destination and card configuration before audio or media requests suspend.
        guard let endpoint = try? currentEndpoint() else { return MinedCard() }
        // Notes can finish out of order. Only the latest attempt may update the settings footer.
        let requestID = UUID()
        latestNoteRequest = requestID
        func reportFailure(_ error: Error) {
            guard endpoint.id == endpointID, latestNoteRequest == requestID, !Task.isCancelled else { return }
            if error is URLError { isAnkiConnectReachable = false }
            connectionMessage = Self.connectionError(error)
        }
        func mediaFailure(_ error: Error, picture: Bool = false) -> MinedCard {
            // Marking the endpoint unreachable can invalidate isSourceCurrent.
            // Check the original destination and playback state first.
            defer { reportFailure(error) }
            let failed = context.requiresStudyMedia && isSourceCurrent() && !Task.isCancelled
            return MinedCard(pictureFailed: picture, studyMediaFailed: failed)
        }
        let options = duplicateOptions(deck: deck, allowDuplicate: allowDupes)
        let forceSync = ankiConnectConfig?.forceSync == true
        let tagList = tags.split(separator: " ").map(String.init)
        let fieldsToExport = cardMappings(for: noteType, context: context)
        let savedExpression = expressionToCache(content["expression"], noteType: noteType, mappings: fieldsToExport)
        let needsAudio = self.needsAudio
        let needsSasayakiAudio = self.needsSasayakiAudio
        // Confirm storage before creating the note, including for mixed HTML fields.
        // An image rejected by Anki must not turn into a successful, pictureless card.
        // Upload once, even when the same cover appears in multiple templates.
        // LocalFileServer links only live long enough for a mobile handoff.
        let image: (bytes: Data, filename: String)?
        if let jpeg = context.video?.picture, needsVideoPicture {
            image = (jpeg, "seiun_frame_\(jpeg.sha1).jpg")
        } else if context.video == nil, fieldsToExport.values.contains(where: { $0.contains(Handlebars.bookCover.rawValue) }),
                  let file = context.coverURL, let bytes = try? Data(contentsOf: file), !bytes.isEmpty {
            let ext = file.pathExtension.lowercased()
            let suffix = ["jpg", "jpeg", "png", "gif", "webp", "avif", "heic", "bmp"].contains(ext) ? ext : "jpg"
            image = (bytes, "seiun_cover_\(bytes.sha1).\(suffix)")
        } else {
            image = nil
        }
        var pictureHTML = ""
        if let (bytes, filename) = image {
            do {
                let stored = try await ankiConnectRequest(endpoint, action: "storeMediaFile", params: [
                    "filename": filename, "data": bytes.base64EncodedString()
                ])
                try AnkiConnectResponse.storedFilename(stored, expected: filename)
                pictureHTML = "<img src=\"\(filename)\">"
            } catch {
                return mediaFailure(error, picture: true)
            }
        }
        // A paused subtitle can change while a media request is in flight.
        // Stop before sending any more media or committing the old card.
        guard isSourceCurrent() else { return MinedCard() }
        var wordSound: String?, sentenceSound: String?
        do {
            if needsAudio, let audio = await Self.wordRecording(content) {
                try Task.checkCancellation()
                guard isSourceCurrent() else { return MinedCard() }
                let filename = "seiun_audio_\(audio.data.sha1).\(audio.fileExtension)"
                wordSound = try await storeSound(audio.data, at: endpoint, filename: filename)
                if context.requiresStudyMedia && wordSound != "[sound:\(filename)]" {
                    return MinedCard(studyMediaFailed: true)
                }
            }
            if needsSasayakiAudio, let data = context.sasayakiAudioData {
                guard isSourceCurrent() else { return MinedCard() }
                sentenceSound = try await storeSound(data, at: endpoint, filename: "seiun_sasayaki_\(data.sha1).m4a")
            }
        } catch {
            return mediaFailure(error)
        }
        // A queued word must stay retryable if any promised media was unavailable.
        if context.requiresStudyMedia {
            guard !pictureHTML.isEmpty, !needsAudio || wordSound != nil,
                  let clip = context.sasayakiAudioData,
                  sentenceSound == "[sound:seiun_sasayaki_\(clip.sha1).m4a]" else {
                return MinedCard(studyMediaFailed: true)
            }
        }
        let lacksAudio = (needsAudio && wordSound == nil)
            || (needsSasayakiAudio && context.sasayakiAudioData != nil && sentenceSound == nil)

        var fields: [String: String] = [:]
        for (field, fieldContent) in fieldsToExport {
            let template = Self.untaggedSounds(fieldContent)
                .replacingOccurrences(of: Handlebars.audio.rawValue, with: wordSound ?? "")
                .replacingOccurrences(of: Handlebars.sasayakiAudio.rawValue, with: sentenceSound ?? "")
            fields[field] = template.replacing(Self.handlebarRegex) { match in
                let marker = String(match.0)
                if marker == Handlebars.bookCover.rawValue || (context.video != nil && marker == Handlebars.videoScreenshot.rawValue) {
                    return pictureHTML
                }
                return handlebarToValue(handlebar: marker, context: context, content: content, singleGlossaries: singleGlossaries)
            }
        }
        
        var note: [String: Any] = [
            "deckName": deck,
            "modelName": noteType,
            "fields": fields,
            "options": options
        ]
        
        if let json = content["dictionaryMedia"],
           let dictionaryMedia = try? JSONDecoder().decode([DictionaryMedia].self, from: Data(json.utf8)) {
            for media in dictionaryMedia {
                guard !media.filename.isEmpty, fields.values.contains(where: { $0.contains(media.filename) }) else { continue }
                guard isSourceCurrent() else { return MinedCard() }
                let mediaData = LookupEngine.shared.getMediaFile(dictName: media.dictionary, mediaPath: media.path)
                let ext = Self.mediaExtension(media.path)
                let filename = ext.isEmpty ? "seiun_dict_\(mediaData.sha1)" : "seiun_dict_\(mediaData.sha1).\(ext)"
                fields = fields.mapValues { $0.replacingOccurrences(of: media.filename, with: filename) }
                guard !mediaData.isEmpty else { return MinedCard() }
                do {
                    let stored = try await ankiConnectRequest(endpoint, action: "storeMediaFile", params: [
                        "filename": filename,
                        "data": mediaData.base64EncodedString()
                    ])
                    try AnkiConnectResponse.storedFilename(stored, expected: filename)
                } catch {
                    return mediaFailure(error)
                }
            }
            note["fields"] = fields
        }
        
        if !tagList.isEmpty {
            note["tags"] = tagList
        }
        
        do {
            guard isSourceCurrent() else { return MinedCard() }
            let result = try await ankiConnectRequest(endpoint, action: "addNote", params: ["note": note])
            _ = try AnkiConnectResponse.noteID(result)
            if endpoint.id == endpointID, latestNoteRequest == requestID { connectionMessage = nil }
            if endpoint.id == endpointID, let savedExpression { connectWords.insert(savedExpression) }
            
            if forceSync {
                _ = try? await ankiConnectRequest(endpoint, action: "sync")
            }
            return MinedCard(status: .added, lacksAudio: lacksAudio)
        } catch {
            reportFailure(error)
            if context.requiresStudyMedia {
                // A server rejection is definitive. A transport error or a
                // malformed success reply might have followed a committed note.
                if case AnkiConnectResponse.Failure.rejected = error { return MinedCard() }
                return MinedCard(studySubmissionUncertain: true)
            }
            return MinedCard()
        }
    }

    func checkDuplicate(word: String) async -> Bool {
        await duplicateWords([word]).contains(word)
    }

    func duplicateWords(_ words: [String]) async -> Set<String> {
        guard !words.isEmpty else { return [] }
        // The popup only knows the expression. If the first field stores a reading,
        // sentence or combined template, probing with the expression can disable a
        // different card. Let Anki check the actual rendered fields on Add.
        if let firstField, fieldMappings[firstField] != Handlebars.expression.rawValue { return [] }
        guard useAnkiConnect else {
            return savedWords.intersection(words)
        }
        
        guard canAddNotes else { return [] }
        guard let noteTypeName = selectedNoteType,
              let noteType = availableNoteTypes.first(where: { $0.name == selectedNoteType }),
              let firstField = noteType.fields.first,
              let deck = selectedDeck else {
            return savedWords.intersection(words)
        }
        
        guard let endpoint = try? currentEndpoint() else { return [] }
        let destination = popupSettings
        let options = duplicateOptions(deck: deck)
        let notes: [[String: Any]] = words.map { word in
            ["deckName": deck, "modelName": noteTypeName, "fields": [firstField: word], "options": options]
        }

        do {
            let result = try await ankiConnectRequest(endpoint, action: "canAddNotesWithErrorDetail", params: ["notes": notes])
            guard let replies = result as? [[String: Any]], replies.count == words.count,
                  destination == popupSettings else { return [] }
            let duplicates = Set(zip(words, replies).compactMap { word, reply in
                AnkiConnectResponse.isDuplicate([reply]) ? word : nil
            })
            connectWords.formUnion(duplicates)
            return duplicates
        } catch {
            return []
        }
    }

    private func duplicateOptions(deck: String, allowDuplicate: Bool? = nil) -> [String: Any] {
        var options: [String: Any] = [:]
        if ankiConnectConfig?.duplicateScope == .collection {
            options["duplicateScope"] = "collection"
        } else {
            options["duplicateScope"] = "deck"
            if ankiConnectConfig?.duplicateScope == .deckroot {
                let rootDeck = deck.split(separator: "::", maxSplits: 1).first.map(String.init) ?? deck
                options["duplicateScopeOptions"] = [
                    "deckName": rootDeck,
                    "checkChildren": true
                ]
            }
        }
        if ankiConnectConfig?.checkAllModels == true {
            var duplicateScopeOptions = options["duplicateScopeOptions"] as? [String: Any] ?? [:]
            duplicateScopeOptions["checkAllModels"] = true
            options["duplicateScopeOptions"] = duplicateScopeOptions
        }
        if let allowDuplicate { options["allowDuplicate"] = allowDuplicate }
        return options
    }

    func updateHandlebar(old: String, new: String) {
        guard old != new else { return }
        func rename(_ template: String) -> String {
            template.replacingOccurrences(of: "\(Handlebars.singleGlossaryPrefix)\(old)}", with: "\(Handlebars.singleGlossaryPrefix)\(new)}")
        }
        fieldMappings = fieldMappings.mapValues(rename)
        mappingHistory.inactive = mappingHistory.inactive.mapValues { $0.mapValues(rename) }
        if var other = otherDestination {
            other.mappings = other.mappings.mapValues(rename)
            other.history.inactive = other.history.inactive.mapValues { $0.mapValues(rename) }
            otherDestination = other
        }
        
        save()
    }
    
    var configForPersistence: AnkiConnectConfig? {
        get {
            var config = ankiConnectConfig
            config?.url = confirmedAddress
            return config
        }
        set {
            ankiConnectConfig = newValue
            confirmedAddress = newValue?.url
        }
    }

    /// Keep the existing top-level AnkiConfig keys for older app versions.
    /// A legacy file belongs to its selected backend only.
    struct SavedSettings: Codable {
        let active: AnkiConfig
        let otherDestination: Destination?

        private enum CodingKeys: CodingKey { case otherDestination }

        init(active: AnkiConfig, otherDestination: Destination?) {
            self.active = active
            self.otherDestination = otherDestination
        }

        init(from decoder: Decoder) throws {
            active = try AnkiConfig(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            otherDestination = try container.decodeIfPresent(Destination.self, forKey: .otherDestination)
        }

        func encode(to encoder: Encoder) throws {
            try active.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(otherDestination, forKey: .otherDestination)
        }
    }

    var savedSettings: SavedSettings {
        let config = AnkiConfig(
            selectedDeck: selectedDeck,
            selectedNoteType: selectedNoteType,
            allowDupes: allowDupes,
            compactGlossaries: compactGlossaries,
            embedMedia: embedMedia,
            fieldMappings: fieldMappings,
            tags: tags,
            availableDecks: availableDecks,
            availableNoteTypes: availableNoteTypes,
            useAnkiConnect: useAnkiConnect,
            ankiConnectConfig: configForPersistence,
            mappingHistory: mappingHistory
        )
        return SavedSettings(active: config, otherDestination: otherDestination)
    }

    func save() {
        
        guard let directory = try? BookStorage.getAppDirectory() else {
            return
        }
        try? BookStorage.save(savedSettings, inside: directory, as: Self.ankiConfig)
    }
    
    private func handlebarToValue(handlebar: String, context: MiningContext, content: [String: String], singleGlossaries: [String: String]) -> String {
        if handlebar.hasPrefix(Handlebars.singleGlossaryPrefix) {
            let dictName = String(handlebar.dropFirst(Handlebars.singleGlossaryPrefix.count).dropLast())
            return singleGlossaries[dictName] ?? ""
        } else if let standardHandlebar = Handlebars(rawValue: handlebar) {
            switch standardHandlebar {
            case .expression:
                return content["expression"] ?? ""
            case .reading:
                return content["reading"] ?? ""
            case .furiganaPlain:
                return content["furiganaPlain"] ?? ""
            case .glossary:
                return content["glossary"] ?? ""
            case .glossaryFirst:
                return content["glossaryFirst"] ?? ""
            case .selectedGlossary:
                return singleGlossaries[content["selectedDictionary"] ?? ""] ?? ""
            case .frequencies:
                return content["frequenciesHtml"] ?? ""
            case .frequencyHarmonicRank:
                return content["freqHarmonicRank"] ?? ""
            case .pitchPositions:
                return content["pitchPositions"] ?? ""
            case .pitchCategories:
                return content["pitchCategories"] ?? ""
            case .sentence:
                return MiningContext.highlighted(content["matched"], in: context.video?.sentence ?? context.sentence,
                                                 at: context.studyRange)
            case .sentenceFurigana:
                return context.video?.readings ?? MiningContext.highlighted(nil, in: context.sentence)
            case .sentenceTranslation:
                return context.video?.translation ?? ""
            case .documentTitle:
                return MiningContext.highlighted(nil, in: context.documentTitle ?? "")
            case .popupSelectionText:
                return MiningContext.highlighted(nil, in: content["popupSelectionText"] ?? "")
            case .videoScreenshot, .bookCover:
                if let video = context.video {
                    guard !useAnkiConnect, let jpeg = video.picture else { return "" }
                    return LocalFileServer.shared.serveMedia(jpeg, extension: "jpg", type: "image/jpeg")
                }
                guard handlebar == Handlebars.bookCover.rawValue,
                      let file = context.coverURL, let bytes = try? Data(contentsOf: file), !bytes.isEmpty else { return "" }
                let ext = Self.mediaExtension(file.path)
                let suffix = ext.isEmpty ? "jpg" : ext
                return LocalFileServer.shared.serveMedia(bytes, extension: suffix, type: mimeType(for: "cover." + suffix))
            case .audio:
                return Self.ankiMobileAudioLink(content["audio"] ?? "")
            case .sasayakiAudio:
                guard let data = context.sasayakiAudioData else { return "" }
                return LocalFileServer.shared.serveSound(data, extension: "m4a")
            }
        }
        return ""
    }
    
    private func load() {
        guard let directory = try? BookStorage.getAppDirectory() else {
            return
        }
        let url = directory.appendingPathComponent(Self.ankiConfig)
        
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)),
              let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(SavedSettings.self, from: data) else {
            return
        }
        restore(settings)
    }

    func restore(_ settings: SavedSettings) {
        resetConnection()
        let config = settings.active
        useAnkiConnect = config.useAnkiConnect ?? false
        otherDestination = settings.otherDestination
        selectedDeck = config.selectedDeck
        selectedNoteType = config.selectedNoteType
        allowDupes = config.allowDupes
        compactGlossaries = config.compactGlossaries ?? false
        embedMedia = config.embedMedia ?? false
        mappingHistory = config.mappingHistory ?? .legacy(config)
        fieldMappings = config.fieldMappings
        tags = config.tags ?? ""
        availableDecks = config.availableDecks
        availableNoteTypes = config.availableNoteTypes
        configForPersistence = config.ankiConnectConfig ?? AnkiConnectConfig(url: nil, timeout: 10, duplicateScope: .collection, forceSync: false)
    }
    
    func importAnkiBackup(from url: URL) throws {
        guard !isImportingBackup else { throw ColpkgError.inProgress }
        isImportingBackup = true
        defer { isImportingBackup = false }
        let words = try Self.extractWordsFromBackup(url: url)
        try Self.saveWords(words)
        mobileWords = words
    }

    func importAnkiBackupAsync(from url: URL) async throws {
        guard !isImportingBackup else { throw ColpkgError.inProgress }
        isImportingBackup = true
        defer { isImportingBackup = false }
        wordsAddedDuringImport = []
        let before = mobileWords
        let imported = try await Task.detached(priority: .userInitiated) {
            try Self.extractWordsFromBackup(url: url)
        }.value
        // A large collection takes minutes. Cards added meanwhile are not in the backup, also when
        // the word was already known here from a card that is gone.
        let words = imported.union(mobileWords.subtracting(before)).union(wordsAddedDuringImport)
        try Self.saveWords(words)
        mobileWords = words
    }

    private nonisolated static func extractWordsFromBackup(url: URL) throws -> Set<String> {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anki-backup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        guard SSZipArchive.unzipFile(
            atPath: url.path(percentEncoded: false),
            toDestination: tempDir.path(percentEncoded: false)
        ) else {
            throw ColpkgError.invalidArchive
        }
        
        let collection = tempDir.appendingPathComponent("collection.anki21b")
        let dbFile = tempDir.appendingPathComponent("\(UUID().uuidString).db")
        try Self.decompressZstd(collection, to: dbFile)
        return try Self.extractExpressionField(from: dbFile)
    }
    
    private func loadWords() {
        guard let url = try? BookStorage.getAppDirectory().appendingPathComponent(AnkiManager.ankiWords),
              let data = try? Data(contentsOf: url),
              let words = try? JSONDecoder().decode(Set<String>.self, from: data) else {
            return
        }
        mobileWords = words
    }
    
    func confirmAnkiMobileNote(_ callback: URL) {
        guard let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems else { return }
        // Legacy callbacks carry just an expression. Custom first fields carry just a draft.
        if let expression = items.first(where: { $0.name == "expression" })?.value, !expression.isEmpty {
            addWord(expression)
        }
        if let draft = items.first(where: { $0.name == "draft" })?.value, !draft.isEmpty {
            NotificationCenter.default.post(name: Self.mobileDraftSaved, object: draft)
        }
    }

    func addWord(_ word: String) {
        // AnkiMobile's confirmation may arrive after switching to AnkiConnect.
        mobileWords.insert(word)
        if isImportingBackup { wordsAddedDuringImport.insert(word) }
        try? Self.saveWords(mobileWords)
    }
    
    private static func saveWords(_ words: Set<String>) throws {
        let file = try BookStorage.getAppDirectory().appendingPathComponent(ankiWords)
        try JSONEncoder().encode(words).write(to: file, options: .atomic)
    }
    
    /// A collection database can be much larger than the package. Keep only
    /// one input and output chunk in memory while expanding it for SQLite.
    private nonisolated static func decompressZstd(_ source: URL, to destination: URL) throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        try Data().write(to: destination, options: .withoutOverwriting)
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        guard let dctx = ZSTD_createDCtx() else { throw ColpkgError.zstd }
        defer { ZSTD_freeDCtx(dctx) }

        let blockSize = ZSTD_DStreamOutSize()
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: blockSize)
        defer { dst.deallocate() }
        var complete = false
        // Without a pool of its own, each chunk stays in memory until the whole file is read.
        while try autoreleasepool(invoking: {
            guard let data = try reader.read(upToCount: ZSTD_DStreamInSize()), !data.isEmpty else { return false }
            try data.withUnsafeBytes { src in
                var input = ZSTD_inBuffer(src: src.baseAddress, size: src.count, pos: 0)
                while true {
                    let before = input.pos
                    var output = ZSTD_outBuffer(dst: dst, size: blockSize, pos: 0)
                    let result = ZSTD_decompressStream(dctx, &output, &input)
                    guard ZSTD_isError(result) == 0 else { throw ColpkgError.zstd }
                    complete = result == 0
                    if output.pos > 0 {
                        try writer.write(contentsOf: Data(bytesNoCopy: dst, count: output.pos, deallocator: .none))
                    }
                    // Flush a full output buffer before asking for more input.
                    if input.pos == input.size && (complete || output.pos < blockSize) { break }
                    if input.pos == before && output.pos == 0 { throw ColpkgError.zstd }
                }
            }
            return true
        }) {}
        guard complete else { throw ColpkgError.zstd }
        try writer.synchronize()
    }
    
    private nonisolated static func extractExpressionField(from url: URL) throws -> Set<String> {
        var db: OpaquePointer?
        let openStatus = sqlite3_open_v2(url.path(percentEncoded: false), &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        guard openStatus == SQLITE_OK, db != nil else {
            throw ColpkgError.sqlite
        }
        
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT flds FROM notes", -1, &stmt, nil) == SQLITE_OK else {
            throw ColpkgError.sqlite
        }
        defer { sqlite3_finalize(stmt) }
        
        var words = Set<String>()
        var stepResult = sqlite3_step(stmt)
        while stepResult == SQLITE_ROW {
            if let row = sqlite3_column_text(stmt, 0) {
                let word = String(cString: row).prefix(while: { $0 != "\u{1f}" })
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !word.isEmpty {
                    words.insert(word)
                }
            }
            stepResult = sqlite3_step(stmt)
        }
        guard stepResult == SQLITE_DONE else {
            throw ColpkgError.sqlite
        }
        return words
    }
    
    private struct Endpoint {
        let id: UUID
        let url: URL
        let timeout: TimeInterval
    }

    private func currentEndpoint(address proposed: String? = nil) throws -> Endpoint {
        guard useAnkiConnect,
              let address = (proposed ?? ankiConnectConfig?.url)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.fragment == nil else {
            throw AnkiConnectError.invalidUrl
        }
        return Endpoint(id: endpointID, url: url, timeout: max(1, TimeInterval(ankiConnectConfig?.timeout ?? 10)))
    }

    private func ankiConnectRequest(_ endpoint: Endpoint, action: String, params: [String: Any]? = nil) async throws -> Any? {
        guard endpoint.id == endpointID else { throw CancellationError() }
        try Task.checkCancellation()
        var body: [String: Any] = ["action": action, "version": 6]
        if let params {
            body["params"] = params
        }
        
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = endpoint.timeout

        let (data, response) = try await URLSession.shared.data(for: request)
        // An acknowledged write already happened. Do not tell the user to retry it.
        guard endpoint.id == endpointID || action == "addNote" else { throw CancellationError() }
        return try AnkiConnectResponse.result(data: data, response: response)
    }
    
    nonisolated static func mediaExtension(_ path: String) -> String {
        let suffix = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard (1...12).contains(suffix.utf8.count), suffix.utf8.allSatisfy({
            (97...122).contains($0) || (48...57).contains($0)
        }) else { return "" }
        return suffix
    }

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
    
    enum AnkiConnectError: LocalizedError {
        case invalidUrl
        case ankiconnectError(String)
        
        var errorDescription: String? {
            switch self {
            case .invalidUrl: "Enter the full AnkiConnect address, including http:// or https://."
            case .ankiconnectError(let error): error
            }
        }
    }
    
    nonisolated enum ColpkgError: LocalizedError {
        case inProgress
        case invalidArchive
        case zstd
        case sqlite
        
        var errorDescription: String? {
            switch self {
            case .inProgress: "An Anki backup is already being imported."
            case .invalidArchive: "Failed to unpack Anki backup archive"
            case .zstd: "Failed to decompress database"
            case .sqlite: "Failed to read notes from Anki database"
            }
        }
    }
}
