//
//  DictionaryManager.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import SwiftUI
import CHoshiDicts
import CxxStdlib

nonisolated enum DictionaryType: String, Sendable {
    case term = "Term"
    case frequency = "Frequency"
    case pitch = "Pitch"
}

@Observable
@MainActor
class DictionaryManager {
    static let shared = DictionaryManager()
    
    private(set) var termDictionaries: [DictionaryInfo] = []
    private(set) var frequencyDictionaries: [DictionaryInfo] = []
    private(set) var pitchDictionaries: [DictionaryInfo] = []
    private(set) var updatableDictionaries: [(DictionaryInfo, DictionaryType)] = []
    private(set) var collapsedDictionaries: Set<String> = []
    private(set) var isImporting = false
    private(set) var isUpdating = false
    /// A dictionary may be replaced or reordered without changing the number of enabled dictionaries.
    private(set) var lookupRevision = 0
    var shouldShowError = false
    var errorMessage = ""
    var currentImport = ""
    /// Installed dictionaries that could not be read, as "Term/JMdict".
    private var unreadable: Set<String> = []
    
    private static let configFileName = "config.json"
    private static let collapsedConfig = "collapsed.json"
    
    private init() {
        // An import the app was closed during leaves its unpacked banks behind, hidden from
        // every listing and included in backups.
        if let dictionaries = try? Self.getDictionariesDirectory() {
            for type in [DictionaryType.term, .frequency, .pitch] {
                BookStorage.removeInterruptedStaging(in: dictionaries.appendingPathComponent(type.rawValue), prefix: DictionaryDownloads.stagingPrefix)
            }
        }
        loadDictionaries()
        rebuildLookupQuery()
        // iOS can launch the app before the first unlock after a restart, when none of these
        // files can be read. They can be by the time the app is on screen.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DictionaryManager.shared.loadUnreadableDictionaries() }
        }
    }
    
    private func loadUnreadableDictionaries() {
        guard !unreadable.isEmpty, !isImporting, !isUpdating else { return }
        let before = unreadable
        loadDictionaries()
        if unreadable != before { rebuildLookupQuery() }
    }
    
    func loadDictionaries() {
        unreadable = []
        loadCollapsedDictionaries()
        updatableDictionaries = []
        let storedTermDicts = (try? getDictionariesFromStorage(type: .term)) ?? []
        let storedFreqDicts = (try? getDictionariesFromStorage(type: .frequency)) ?? []
        let storedPitchDicts = (try? getDictionariesFromStorage(type: .pitch)) ?? []
        
        if let config = try? loadDictionaryConfig() {
            termDictionaries = collectDictionaries(storedDicts: storedTermDicts, configDicts: config.termDictionaries)
            frequencyDictionaries = collectDictionaries(storedDicts: storedFreqDicts, configDicts: config.frequencyDictionaries)
            pitchDictionaries = collectDictionaries(storedDicts: storedPitchDicts, configDicts: config.pitchDictionaries)
        } else {
            termDictionaries = storedTermDicts
            frequencyDictionaries = storedFreqDicts
            pitchDictionaries = storedPitchDicts
        }
    }
    
    /// The welcome glossary contains lesson-specific definitions, even for common
    /// particles. Keep it out of search, mining, and every other reader.
    static func termPaths(_ dictionaries: [DictionaryInfo]) -> (general: [URL], welcome: URL?) {
        let enabled = dictionaries.filter(\.isEnabled)
        return (enabled.filter { $0.index.title != TutorialManga.glossaryTitle && $0.index.title != "The Bookmark Cat Glossary" }.map(\.path),
                enabled.first { $0.index.title == TutorialManga.glossaryTitle }?.path)
    }

    var welcomeGlossary: URL? { Self.termPaths(termDictionaries).welcome }

    func rebuildLookupQuery() {
        let enabledTermPaths = Self.termPaths(termDictionaries).general
        
        let enabledFreqPaths = frequencyDictionaries
            .filter { $0.isEnabled }
            .map { $0.path }
        
        let enabledPitchPaths = pitchDictionaries
            .filter { $0.isEnabled }
            .map { $0.path }
        
        LookupEngine.shared.buildQuery(termPaths: enabledTermPaths, freqPaths: enabledFreqPaths, pitchPaths: enabledPitchPaths)
        lookupRevision &+= 1
    }
    
    func collectDictionaries(storedDicts: [DictionaryInfo], configDicts: [DictionaryConfig.DictionaryEntry]) -> [DictionaryInfo] {
        var result: [DictionaryInfo] = []
        
        // collect dictionaries that are saved in config
        for configDict in configDicts.sorted(by: { $0.order < $1.order }) {
            if let stored = storedDicts.first(where: { $0.path.lastPathComponent == configDict.fileName }) {
                var dictInfo = stored
                dictInfo.isEnabled = configDict.isEnabled
                dictInfo.order = configDict.order
                result.append(dictInfo)
            }
        }
        
        // append remaining dicts that were imported
        let currentResult = Set(result.map({ $0.path.lastPathComponent }))
        for storedDict in storedDicts {
            if !currentResult.contains(storedDict.path.lastPathComponent) {
                var dictInfo = storedDict
                dictInfo.isEnabled = true
                dictInfo.order = result.count
                result.append(dictInfo)
            }
        }
        return result
    }
    
    func getDictionariesFromStorage(type: DictionaryType) throws -> [DictionaryInfo] {
        let directory = try Self.getDictionariesDirectory()
            .appendingPathComponent(type.rawValue)
        
        if !FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        
        return try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        .compactMap {
            let values = try $0.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                try? BookStorage.delete(at: $0)
                return nil
            }
            guard let index = BookStorage.load(DictionaryIndex.self, from: $0.appendingPathComponent("index.json")),
                  DictionaryDownloads.isImportedDictionary(at: $0) else {
                if DictionaryDownloads.isUnfinished(at: $0) { try? BookStorage.delete(at: $0) }
                else { unreadable.insert("\(type.rawValue)/\($0.lastPathComponent)") }
                return nil
            }
            let result = DictionaryInfo(index: index, path: $0)
            if index.isUpdatable && !index.indexUrl.isEmpty && !index.downloadUrl.isEmpty {
                updatableDictionaries.append((result, type))
            }
            return result
        }
    }
    
    private func loadDictionaryConfig() throws -> DictionaryConfig? {
        let configURL = try Self.getDictionariesDirectory()
            .appendingPathComponent(Self.configFileName)
        
        if FileManager.default.fileExists(atPath: configURL.path(percentEncoded: false)) {
            let data = try Data(contentsOf: configURL)
            let decoder = JSONDecoder()
            return try decoder.decode(DictionaryConfig.self, from: data)
        }
        return nil
    }
    
    private func loadCollapsedDictionaries() {
        collapsedDictionaries = []
        do {
            let configURL = try Self.getDictionariesDirectory()
                .appendingPathComponent(Self.collapsedConfig)
            
            if FileManager.default.fileExists(atPath: configURL.path(percentEncoded: false)) {
                let data = try Data(contentsOf: configURL)
                let decoder = JSONDecoder()
                collapsedDictionaries = try decoder.decode(Set<String>.self, from: data)
            }
        } catch {
            collapsedDictionaries = []
        }
    }
    
    private func saveDictionaryConfig() {
        let saved = unreadable.isEmpty ? nil : try? loadDictionaryConfig()
        // A dictionary that cannot be read now keeps its place and choice for when it can.
        func entries(_ shown: [DictionaryInfo], _ type: DictionaryType, _ saved: [DictionaryConfig.DictionaryEntry]?) -> [DictionaryConfig.DictionaryEntry] {
            shown.map {
                DictionaryConfig.DictionaryEntry(
                    fileName: $0.path.lastPathComponent,
                    isEnabled: $0.isEnabled,
                    order: $0.order
                )
            } + (saved ?? []).filter { unreadable.contains("\(type.rawValue)/\($0.fileName)") }
        }
        let config = DictionaryConfig(
            termDictionaries: entries(termDictionaries, .term, saved?.termDictionaries),
            frequencyDictionaries: entries(frequencyDictionaries, .frequency, saved?.frequencyDictionaries),
            pitchDictionaries: entries(pitchDictionaries, .pitch, saved?.pitchDictionaries)
        )
        
        guard let configURL = try? Self.getDictionariesDirectory()
            .appendingPathComponent(Self.configFileName) else {
            return
        }
        
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(config)
            
            let directory = configURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            
            try data.write(to: configURL, options: .atomic)
        } catch {
            showError("Failed to save dictionary config: \(error.localizedDescription)")
        }
    }
    
    func saveCollapsedDictionaries() {
        guard let configURL = try? Self.getDictionariesDirectory()
            .appendingPathComponent(Self.collapsedConfig) else {
            return
        }
        
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(collapsedDictionaries)
            
            let directory = configURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            
            try data.write(to: configURL, options: .atomic)
        } catch {
            showError("Failed to save collapsed dictionaries: \(error.localizedDescription)")
        }
    }
    
    typealias StarterDictionary = (name: String, url: String, type: DictionaryType)

    nonisolated static func starterDictionaries(from response: Any) throws -> [StarterDictionary] {
        let invalid = HoshiCore.Failure(reason: "Couldn’t load the starter dictionary list. You can continue and import dictionaries in Settings.")
        guard let catalog = response as? [[String: Any]] else { throw invalid }
        let starters: [StarterDictionary] = try catalog.filter { $0["starter"] as? Bool == true }.map { item in
            guard let name = item["name"] as? String, !name.isEmpty,
                  let url = (item["appleIndexUrl"] as? String) ?? (item["indexUrl"] as? String), !url.isEmpty,
                  let rawType = item["type"] as? String, let type = DictionaryType(rawValue: rawType),
                  type == .term || type == .frequency else { throw invalid }
            return (name, url, type)
        }
        // An empty or partial catalog must never make setup report both dictionaries installed.
        guard starters.contains(where: { $0.type == .term }),
              starters.contains(where: { $0.type == .frequency }) else { throw invalid }
        return starters
    }

    nonisolated private static func recommendedDictionaries() throws -> [StarterDictionary] {
        try starterDictionaries(from: HoshiCore.call("dictionary.catalog", payload: [:]))
    }

    private func hasRecommendedDictionary(from source: String, type: DictionaryType) -> Bool {
        let dictionaries = type == .term ? termDictionaries : frequencyDictionaries
        return dictionaries.contains { $0.index.indexUrl == source }
    }

    /// The sample manga's glossary knows only its own few words, so it does not count.
    static func canLookUpWords(_ dictionaries: [DictionaryInfo]) -> Bool {
        !termPaths(dictionaries).general.isEmpty
    }

    var canLookUpWords: Bool { Self.canLookUpWords(termDictionaries) }

    /// What a tap on a word says when nothing was found.
    var noMatchMessage: String {
        canLookUpWords ? "No dictionary match for this word."
            : "No dictionary match. Install a dictionary in Settings to look up words."
    }

    var hasRecommendedDictionaries: Bool {
        guard let starters = try? Self.recommendedDictionaries() else { return false }
        return starters.allSatisfy { hasRecommendedDictionary(from: $0.url, type: $0.type) }
    }

    func importRecommendedDictionaries(completion: (@MainActor (Bool) -> Void)? = nil) {
        guard !isImporting, !isUpdating else { completion?(false); return }
        shouldShowError = false
        errorMessage = ""
        currentImport = "Preparing dictionaries"
        isImporting = true
        
        Task.detached {
            var tempFiles: [URL] = []
            defer {
                for file in tempFiles {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            
            do {
                for (name, url, type) in try Self.recommendedDictionaries() {
                    if await self.hasRecommendedDictionary(from: url, type: type) { continue }
                    await MainActor.run {
                        self.currentImport = "Fetching \(name)"
                    }
                    
                    guard let indexURL = URL(string: url) else { throw URLError(.badURL) }
                    let remoteIndex = try await DictionaryDownloads.index(from: indexURL)

                    // A retry keeps the dictionaries an earlier attempt already installed.
                    let installed = await MainActor.run {
                        let dictionaries = type == .term ? self.termDictionaries : self.frequencyDictionaries
                        return dictionaries.contains { $0.index.title == remoteIndex.title }
                    }
                    if installed { continue }

                    await MainActor.run {
                        self.currentImport = "Downloading \(remoteIndex.title)"
                    }

                    guard let downloadURL = URL(string: remoteIndex.downloadUrl) else { throw URLError(.badURL) }
                    let temp = try await DictionaryDownloads.archive(from: downloadURL)
                    tempFiles.append(temp)
                    
                    await MainActor.run {
                        self.currentImport = "Importing \(remoteIndex.title)"
                    }
                    
                    let destination = try await Self.getDictionariesDirectory().appendingPathComponent(type.rawValue)
                    try DictionaryDownloads.importArchive(at: temp, to: destination)
                    await MainActor.run {
                        self.loadDictionaries()
                        self.saveDictionaryConfig()
                        self.rebuildLookupQuery()
                    }
                }
                
                await MainActor.run {
                    self.isImporting = false
                    self.loadDictionaries()
                    self.saveDictionaryConfig()
                    self.rebuildLookupQuery()
                    completion?(true)
                }
            } catch {
                await MainActor.run {
                    self.isImporting = false
                    let message = "\(self.currentImport): \(error.localizedDescription)"
                    if completion == nil { self.showError(message) }
                    else { self.errorMessage = message }
                    completion?(false)
                }
            }
        }
    }
    
    func importDictionary(from urls: [URL], type: DictionaryType) {
        guard !isImporting, !isUpdating else { return }
        let destinationURL: URL
        do {
            destinationURL = try Self.getDictionariesDirectory()
                .appendingPathComponent(type.rawValue)
        } catch {
            showError("Failed to import dictionary: \(error.localizedDescription)")
            return
        }
        
        isImporting = true
        
        Task.detached {
            var imported: [String] = []
            var failed: [String] = []
            
            for url in urls {
                await MainActor.run {
                    self.currentImport = "Importing \(url.lastPathComponent)"
                }
                
                let current = url.lastPathComponent
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed { url.stopAccessingSecurityScopedResource() }
                }
                
                do {
                    _ = try DictionaryDownloads.importArchive(at: url, to: destinationURL)
                    imported.append(current)
                } catch {
                    failed.append(current)
                }
            }
            
            await MainActor.run {
                self.isImporting = false
                
                if !imported.isEmpty {
                    self.loadDictionaries()
                    self.saveDictionaryConfig()
                    self.rebuildLookupQuery()
                }
                
                if imported.isEmpty {
                    self.showError("failed to import dictionary")
                } else if !failed.isEmpty {
                    self.showError("some dictionaries could not be imported:\n\(failed.joined(separator: "\n"))")
                }
            }
        }
    }
    
    func updateDictionaries() {
        guard !isImporting, !isUpdating else { return }
        let dictionaries = updatableDictionaries
        isUpdating = true
        Task.detached {
            var tempFiles: [URL] = []
            defer {
                for file in tempFiles {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            do {
                for (dictionary, type) in dictionaries {
                    let index = dictionary.index
                    await MainActor.run {
                        self.currentImport = "Checking \(index.title)"
                    }
                    
                    guard let indexURL = URL(string: index.indexUrl) else { continue }
                    let remoteIndex = try await DictionaryDownloads.index(from: indexURL)

                    if index.revision == remoteIndex.revision {
                        continue
                    }

                    await MainActor.run {
                        self.currentImport = "Downloading \(remoteIndex.title)"
                    }

                    guard let downloadURL = URL(string: remoteIndex.downloadUrl) else { continue }
                    let temp = try await DictionaryDownloads.archive(from: downloadURL)
                    tempFiles.append(temp)
                    
                    await MainActor.run {
                        self.currentImport = "Importing \(remoteIndex.title)"
                    }
                    
                    let destination = try await Self.getDictionariesDirectory().appendingPathComponent(type.rawValue)
                    let importedTitle = try DictionaryDownloads.importArchive(at: temp, to: destination)
                    
                    await MainActor.run {
                        self.loadDictionaries()
                        let old = dictionary.index.title
                        let new = importedTitle
                        if old != new {
                            if let currentIndex = self.getDictionaryIndex(title: old, type: type) {
                                let wasEnabled = self.isDictionaryEnabled(at: currentIndex, type: type)
                                self.deleteDictionary(indexSet: IndexSet(integer: currentIndex), type: type)
                                // The re-imported dictionary should be findable by its new title, but
                                // if a title mismatch/collision means it isn't, skip the enable/move
                                // rather than force-unwrapping into a crash.
                                if let importedIndex = self.getDictionaryIndex(title: new, type: type) {
                                    self.setDictionaryEnabled(index: importedIndex, enabled: wasEnabled, type: type)
                                    self.moveDictionary(from: IndexSet(integer: importedIndex), to: currentIndex, type: type)
                                }
                                AnkiManager.shared.updateHandlebar(old: old, new: new)
                                if self.collapsedDictionaries.contains(old) {
                                    self.collapsedDictionaries.remove(old)
                                    self.collapsedDictionaries.insert(new)
                                    self.saveCollapsedDictionaries()
                                }
                            }
                        } else {
                            self.rebuildLookupQuery()
                        }
                    }
                }
                
                await MainActor.run {
                    self.isUpdating = false
                }
            } catch {
                await MainActor.run {
                    self.isUpdating = false
                    self.showError("Failed to update dictionaries: \(error.localizedDescription)")
                }
            }
        }
    }
    
    func toggleDictionary(id: UUID, enabled: Bool, type: DictionaryType) {
        switch type {
        case .term:
            guard let index = termDictionaries.firstIndex(where: { $0.id == id }) else { return }
            termDictionaries[index].isEnabled = enabled
        case .frequency:
            guard let index = frequencyDictionaries.firstIndex(where: { $0.id == id }) else { return }
            frequencyDictionaries[index].isEnabled = enabled
        case .pitch:
            guard let index = pitchDictionaries.firstIndex(where: { $0.id == id }) else { return }
            pitchDictionaries[index].isEnabled = enabled
        }
        saveDictionaryConfig()
        rebuildLookupQuery()
    }
    
    /// A drag can finish after the dictionary list has been refreshed. Even an
    /// in-bounds offset can then point at a different dictionary.
    nonisolated static func acceptsEdit(_ offsets: IndexSet, destination: Int? = nil,
                                        displayed: [UUID]?, current: [UUID]) -> Bool {
        if let displayed, displayed != current { return false }
        if let destination, !(0...current.count).contains(destination) { return false }
        return offsets.allSatisfy { current.indices.contains($0) }
    }

    private func dictionaryIDs(_ type: DictionaryType) -> [UUID] {
        switch type {
        case .term: termDictionaries.map(\.id)
        case .frequency: frequencyDictionaries.map(\.id)
        case .pitch: pitchDictionaries.map(\.id)
        }
    }

    func moveDictionary(from: IndexSet, to: Int, type: DictionaryType, displayed: [UUID]? = nil) {
        guard Self.acceptsEdit(from, destination: to, displayed: displayed, current: dictionaryIDs(type)) else { return }
        switch type {
        case .term:
            termDictionaries.move(fromOffsets: from, toOffset: to)
        case .frequency:
            frequencyDictionaries.move(fromOffsets: from, toOffset: to)
        case .pitch:
            pitchDictionaries.move(fromOffsets: from, toOffset: to)
        }
        updateOrder(type: type)
        saveDictionaryConfig()
        rebuildLookupQuery()
    }
    
    func updateOrder(type: DictionaryType) {
        switch type {
        case .term:
            for index in termDictionaries.indices {
                termDictionaries[index].order = index
            }
        case .frequency:
            for index in frequencyDictionaries.indices {
                frequencyDictionaries[index].order = index
            }
        case .pitch:
            for index in pitchDictionaries.indices {
                pitchDictionaries[index].order = index
            }
        }
    }
    
    func deleteDictionary(indexSet: IndexSet, type: DictionaryType, displayed: [UUID]? = nil) {
        guard Self.acceptsEdit(indexSet, displayed: displayed, current: dictionaryIDs(type)) else { return }
        switch type {
        case .term:
            for index in indexSet.reversed() where termDictionaries.indices.contains(index) {
                let dictionary = termDictionaries[index]
                try? BookStorage.delete(at: dictionary.path)
                termDictionaries.remove(at: index)
                updatableDictionaries.removeAll{ $0.0.index.title == dictionary.index.title }
            }
        case .frequency:
            for index in indexSet.reversed() where frequencyDictionaries.indices.contains(index) {
                let dictionary = frequencyDictionaries[index]
                try? BookStorage.delete(at: dictionary.path)
                frequencyDictionaries.remove(at: index)
                updatableDictionaries.removeAll{ $0.0.index.title == dictionary.index.title }
            }
        case .pitch:
            for index in indexSet.reversed() where pitchDictionaries.indices.contains(index) {
                let dictionary = pitchDictionaries[index]
                try? BookStorage.delete(at: dictionary.path)
                pitchDictionaries.remove(at: index)
                updatableDictionaries.removeAll{ $0.0.index.title == dictionary.index.title }
            }
        }
        updateOrder(type: type)
        saveDictionaryConfig()
        rebuildLookupQuery()
    }
    
    func toggleCollapsedDictionary(title: String) {
        if collapsedDictionaries.contains(title) {
            collapsedDictionaries.remove(title)
        } else {
            collapsedDictionaries.insert(title)
        }
        saveCollapsedDictionaries()
    }
    
    private func isDictionaryEnabled(at index: Int, type: DictionaryType) -> Bool {
        switch type {
        case .term:
            termDictionaries[index].isEnabled
        case .frequency:
            frequencyDictionaries[index].isEnabled
        case .pitch:
            pitchDictionaries[index].isEnabled
        }
    }
    
    private func setDictionaryEnabled(index: Int, enabled: Bool, type: DictionaryType) {
        switch type {
        case .term:
            termDictionaries[index].isEnabled = enabled
        case .frequency:
            frequencyDictionaries[index].isEnabled = enabled
        case .pitch:
            pitchDictionaries[index].isEnabled = enabled
        }
    }
    
    private func getDictionaryIndex(title: String, type: DictionaryType) -> Int? {
        switch type {
        case .term:
            termDictionaries.firstIndex { $0.index.title == title }
        case .frequency:
            frequencyDictionaries.firstIndex { $0.index.title == title }
        case .pitch:
            pitchDictionaries.firstIndex { $0.index.title == title }
        }
    }
    
    private static func getDictionariesDirectory() throws -> URL {
        try BookStorage.getAppDirectory().appendingPathComponent("Dictionaries")
    }
    
    private func showError(_ message: String) {
        errorMessage = message
        shouldShowError = true
    }
}
