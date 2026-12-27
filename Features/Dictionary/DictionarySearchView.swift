//
//  DictionarySearchView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import CHoshiDicts

struct DictionarySearchView: View {
    @Environment(UserConfig.self) private var userConfig
    @Environment(\.tabBarPlacement) private var tabBarPlacement
    @State private var query: String = ""
    @State private var lastQuery: String = ""
    /// Identifies the page that shows the current results. A page loads its HTML once, so it
    /// must be replaced in the same update that sets its content, never before the lookup.
    @State private var resultsPage = 0
    @State private var renderedSettings: ResultSettings?
    @State private var content: String = ""
    @State private var dictionaryStyles: [String: String] = [:]
    @State private var lookupEntries: [[String: Any]] = []
    @State private var hasSearched = false
    @State private var searchFocused = false
    @State private var didInitialQuery = false
    @State private var popups: [PopupItem] = []
    @State private var clearSelection: Bool = false
    @State private var showDictionaries = false
    var initialQuery: String = ""
    var initialAutofocus: Bool = true
    var shouldFocus: Bool = false
    
    private var usesTopTabBarLayout: Bool {
        tabBarPlacement == .topBar
    }
    
    private var searchBarInset: CGFloat {
        usesTopTabBarLayout ? 100 : 50
    }
    
    private var tabBarInset: CGFloat {
        usesTopTabBarLayout ? 0 : 45
    }
    
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                PopupWebView(
                    content: content,
                    position: .zero,
                    clearSelection: clearSelection,
                    dictionaryStyles: dictionaryStyles,
                    lookupEntries: lookupEntries,
                    onMine: { minedContent in
                        await AnkiManager.shared.addNote(content: minedContent, context: MiningContext(sentence: lastQuery, documentTitle: nil, coverURL: nil))
                    },
                    onLookupRedirect: { query in
                        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return [] }
                        let snapshot = await LookupEngine.shared.lookupAsync(
                            trimmed,
                            maxResults: userConfig.maxResults,
                            scanLength: trimmed.unicodeScalars.count
                        )
                        guard !Task.isCancelled else { return [] }
                        return snapshot.results.map { PopupView.entryDict(from: $0) }
                    },
                    onTextSelected: {
                        closePopups()
                        return await handleTextSelection($0, maxResults: userConfig.maxResults, scanLength: userConfig.scanLength, isVertical: false, isFullWidth: false)
                    },
                    onTapOutside: closePopups
                )
                .id(resultsPage)
                
                ForEach($popups) { $popup in
                    let popupId = popup.id
                    PopupView(
                        userConfig: userConfig,
                        isVisible: $popup.showPopup,
                        selectionData: popup.currentSelection,
                        lookupResults: popup.lookupResults,
                        dictionaryStyles: popup.dictionaryStyles,
                        screenSize: geometry.size,
                        isVertical: popup.isVertical,
                        isFullWidth: popup.isFullWidth,
                        topInset: max(geometry.safeAreaInsets.top, UIApplication.topSafeArea + searchBarInset),
                        bottomInset: max(geometry.safeAreaInsets.bottom, max(UIApplication.bottomSafeArea, 30) + tabBarInset),
                        coverURL: nil,
                        documentTitle: nil,
                        clearSelection: popup.clearSelection,
                        onTextSelected: {
                            if let index = popups.firstIndex(where: { $0.id == popupId }) {
                                closeChildPopups(parent: index)
                            }
                            return await handleTextSelection($0, maxResults: userConfig.maxResults, scanLength: userConfig.scanLength, isVertical: false, isFullWidth: false)
                        },
                        onTapOutside: {
                            if let index = popups.firstIndex(where: { $0.id == popupId }) {
                                closeChildPopups(parent: index)
                            }
                        },
                        onSwipeDismiss: {
                            guard let index = popups.firstIndex(where: { $0.id == popupId }),
                                  popups.indices.contains(index) else {
                                return
                            }
                            if index == 0 {
                                clearSelection.toggle()
                                closePopups()
                            } else if popups.indices.contains(index - 1) {
                                popups[index - 1].clearSelection.toggle()
                                closeChildPopups(parent: index - 1)
                            }
                        }
                    )
                    .zIndex(Double(100 + (popups.firstIndex(where: { $0.id == popupId }) ?? 0)))
                }
            }
            .onChange(of: geometry.size) { oldSize, newSize in
                if oldSize != .zero && oldSize != newSize {
                    clearSelection.toggle()
                    closePopups()
                }
            }
            .overlay(alignment: .top) {
                LinearGradient(colors: [Color(.systemBackground), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: max(geometry.safeAreaInsets.top, UIApplication.topSafeArea + 50))
                    .allowsHitTesting(false)
            }
        }
        // Typed searches and their stacked definitions stay local until the reader taps Add.
        .environment(\.localAnkiDuplicateChecks, true)
        .ignoresSafeArea()
        .overlay { if content.isEmpty { emptyPage } }
        .safeAreaInset(edge: .top) {
            DictionarySearchBar(text: $query, isFocused: $searchFocused) {
                Task { await runLookup() }
            }
        }
        .onChange(of: shouldFocus) {
            searchFocused = true
        }
        .onDisappear { closePopups() }
        .onChange(of: resultSettings) { _, settings in refreshResultIfNeeded(settings) }
        // A dictionary was installed or turned on: the word may be in it.
        .onChange(of: DictionaryManager.shared.canLookUpWords) { _, ready in
            if ready, content.isEmpty, !lastQuery.isEmpty { Task { await runLookup() } }
        }
        .sheet(isPresented: $showDictionaries) {
            NavigationStack {
                DictionaryView().toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { showDictionaries = false } }
                }
            }
        }
        .onAppear {
            refreshResultIfNeeded(resultSettings)
            if !didInitialQuery && !initialQuery.isEmpty {
                query = initialQuery
                Task { await runLookup() }
            }
            if initialAutofocus || didInitialQuery {
                searchFocused = false
                Task { @MainActor in
                    searchFocused = true
                }
            } else {
                searchFocused = false
                didInitialQuery = true
            }
        }
    }
    
    /// What the page says while it has no results to show.
    private var emptyPage: some View {
        let missing = !DictionaryManager.shared.canLookUpWords
        let turnedOff = missing && DictionaryManager.canLookUpWords(DictionaryManager.shared.termDictionaries.map {
            var dictionary = $0
            dictionary.isEnabled = true
            return dictionary
        })
        return ContentUnavailableView {
            if !lastQuery.isEmpty {
                Label("No results for “\(lastQuery)”", systemImage: "magnifyingglass")
            } else if missing {
                Label(turnedOff ? "Your dictionaries are turned off" : "No dictionary installed", systemImage: "character.book.closed")
            } else {
                Label("Look up a Japanese word", systemImage: "character.book.closed")
            }
        } description: {
            if missing {
                Text("\(turnedOff ? "Turn on" : "Download") a dictionary to look up words while you read, listen and watch.")
            } else if !lastQuery.isEmpty {
                Text("Type the word in Japanese, in kanji or kana.")
            }
        } actions: {
            if missing {
                Button(turnedOff ? "Open dictionaries" : "Get dictionaries") { showDictionaries = true }
                    .accessibilityIdentifier("dictionary-search-install")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dictionary-search-empty")
    }

    private func runLookup() async {
        closePopups()
        
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        hasSearched = true
        
        guard !trimmed.isEmpty else {
            showNothing(for: trimmed)
            return
        }
        
        let generation = lookupGeneration
        let snapshot = await LookupEngine.shared.lookupAsync(trimmed, maxResults: userConfig.maxResults, scanLength: userConfig.scanLength)
        guard !Task.isCancelled, generation == lookupGeneration, query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
        let results = snapshot.results
        if results.isEmpty {
            showNothing(for: trimmed)
            return
        }
        
        dictionaryStyles = snapshot.styles
        lookupEntries = results.map { PopupView.entryDict(from: $0) }
        lastQuery = trimmed
        renderResult(resultSettings, refreshing: false)
    }
    
    private func showNothing(for query: String) {
        content = ""
        renderedSettings = nil
        lookupEntries = []
        dictionaryStyles = [:]
        lastQuery = query
        resultsPage += 1
    }
    
    @State private var lookupGeneration = 0
    private func handleTextSelection(_ selection: SelectionData, maxResults: Int, scanLength: Int,  isVertical: Bool, isFullWidth: Bool) async -> Int? {
        guard !Task.isCancelled else { return nil }
        lookupGeneration += 1
        let generation = lookupGeneration
        let snapshot = await LookupEngine.shared.lookupTapAsync(
            selection.text, maxResults: maxResults, scanLength: scanLength, precedingText: selection.precedingText
        )
        guard !Task.isCancelled, lookupGeneration == generation else { return nil }
        let lookupResults = snapshot.results
        let dictionaryStyles = snapshot.styles
        guard !lookupResults.isEmpty else { return nil }
        let popup = PopupItem(
            showPopup: false,
            currentSelection: selection,
            lookupResults: lookupResults,
            dictionaryStyles: dictionaryStyles,
            isVertical: isVertical,
            isFullWidth: isFullWidth,
            clearSelection: false
        )
        popups.append(popup)
        
        if let firstResult = lookupResults.first {
            withAnimation(.default.speed(2.2)) {
                popups = popups.map {
                    var p = $0
                    if p.id == popup.id {
                        p.showPopup = true
                    }
                    return p
                }
            }
            // `String(firstResult.matched)` stops resolving here ("no exact matches in call to
            // initializer") once the surrounding file gets heavy enough for the type-checker — the
            // documented CHoshiDicts interop fallback (see CxxStringInterop.swift).
            return cxxStringToSwift(firstResult.matched).unicodeScalars.count
        }
        return nil
    }

    private func closePopups() {
        lookupGeneration += 1
        let popupIds = Set(popups.map(\.id))
        withAnimation(.default.speed(2.4)) {
            for index in popups.indices {
                popups[index].showPopup = false
            }
        } completion: {
            popups.removeAll { popupIds.contains($0.id) }
        }
    }
    
    private func closeChildPopups(parent: Int) {
        lookupGeneration += 1
        var popupIds: Set<UUID> = []
        withAnimation(.default.speed(2.4)) {
            for index in popups.indices.dropFirst(parent + 1) {
                popups[index].showPopup = false
                popupIds.insert(popups[index].id)
            }
        } completion: {
            popups.removeAll { popupIds.contains($0.id) }
        }
    }
    
    /// The web view reads these options only when it loads. Include the destination even if
    /// the buttons look identical, since a checkmark belongs to the previous destination.
    private struct ResultSettings: Equatable {
        let deck, noteType, endpoint: String?
        let duplicateScope: DuplicateScope?
        let checkAllModels: Bool
        let fieldMappings: [String: String]
        let canMine, useAnkiConnect, needsAudio, allowDupes, embedMedia, compactGlossaries: Bool
        let audioSources: [String]
        let audioEnableAutoplay: Bool
        let audioPlaybackMode: String
    }

    private var resultSettings: ResultSettings {
        let anki = AnkiManager.shared
        let connection = anki.useAnkiConnect ? anki.ankiConnectConfig : nil
        return ResultSettings(
            deck: anki.selectedDeck, noteType: anki.selectedNoteType, endpoint: connection?.url,
            duplicateScope: connection?.duplicateScope, checkAllModels: connection?.checkAllModels ?? false,
            fieldMappings: anki.fieldMappings, canMine: anki.canAddNotes, useAnkiConnect: anki.useAnkiConnect,
            needsAudio: anki.needsAudio, allowDupes: anki.allowDupes, embedMedia: anki.embedMedia,
            compactGlossaries: anki.compactGlossaries, audioSources: userConfig.enabledAudioSources,
            audioEnableAutoplay: userConfig.audioEnableAutoplay, audioPlaybackMode: userConfig.audioPlaybackMode.rawValue
        )
    }

    private func refreshResultIfNeeded(_ settings: ResultSettings) {
        guard !lookupEntries.isEmpty, settings != renderedSettings else { return }
        if !popups.isEmpty { closePopups() }
        // Preserve the submitted word even if the search field contains a newer, unsent edit.
        renderResult(settings, refreshing: true)
    }

    private func renderResult(_ settings: ResultSettings, refreshing: Bool) {
        let collapsedDictionaries = userConfig.collapseMode == .custom
        ? ((try? JSONEncoder().encode(DictionaryManager.shared.collapsedDictionaries))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]") : "[]"
        let audioSources = (try? JSONEncoder().encode(settings.audioSources))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let customCSS = (try? JSONSerialization.data(withJSONObject: userConfig.customCSS, options: .fragmentsAllowed))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""

        // Hoist every interpolated value into a typed local so the large multiline string literal
        // type-checks trivially. Mixed Bool/String/enum interpolations inside one big literal are
        // exactly the kind of expression that can trip "unable to type-check in reasonable time" and
        // cascade into spurious CHoshiDicts `String(...)` interop errors elsewhere in the file.
        let collapseMode: String = userConfig.collapseMode.rawValue
        let expandFirstDictionary: Bool = userConfig.expandFirstDictionary
        let compactGlossaries: Bool = userConfig.compactGlossaries
        let showExpressionTags: Bool = userConfig.showExpressionTags
        let harmonicFrequency: Bool = userConfig.harmonicFrequency
        let deduplicatePitchAccents: Bool = userConfig.deduplicatePitchAccents
        let compactPitchAccents: Bool = userConfig.compactPitchAccents
        content = """
        <style>.overlay { padding-bottom: 90px; }</style>
        <script>
            window.collapseMode = "\(collapseMode)";
            window.expandFirstDictionary = \(expandFirstDictionary);
            window.collapsedDictionaries = \(collapsedDictionaries);
            window.compactGlossaries = \(compactGlossaries);
            window.showExpressionTags = \(showExpressionTags);
            window.harmonicFrequency = \(harmonicFrequency);
            window.deduplicatePitchAccents = \(deduplicatePitchAccents);
            window.compactPitchAccents = \(compactPitchAccents);
            window.refreshingResult = \(refreshing);
            window.audioSources = \(audioSources);
            window.audioEnableAutoplay = \(settings.audioEnableAutoplay);
            window.audioPlaybackMode = "\(settings.audioPlaybackMode)";
            window.needsAudio = \(settings.needsAudio);
            window.allowDupes = \(settings.allowDupes);
            window.canMine = \(settings.canMine);
            window.useAnkiConnect = \(settings.useAnkiConnect);
            window.embedMedia = \(settings.embedMedia);
            window.compactGlossariesAnki = \(settings.compactGlossaries);
            window.customCSS = \(customCSS);
        </script>
        <div style="height: 50px;"></div>
        <div id="entries-container" style="min-height: 100vh;"></div>
        """
        renderedSettings = settings
        resultsPage += 1
    }
}

struct DictionarySearchBar: View {
    @Binding var text: String
    @Binding var isFocused: Bool
    let onSubmit: () -> Void
    
    var body: some View {
        if #available(iOS 26, *) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)
                
                CustomSearchField(searchText: $text, isFocused: $isFocused, onSubmit: onSubmit)
                    .frame(maxWidth: .infinity, alignment: .leading)
                
                if !text.isEmpty {
                    Button {
                        text = ""
                        isFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .glassEffect(.regular.interactive())
            .contentShape(Capsule())
            .frame(maxWidth: 640)
            .padding(.horizontal, 20)
        }
        else {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)
                
                CustomSearchField(searchText: $text, isFocused: $isFocused, onSubmit: onSubmit)
                    .frame(maxWidth: .infinity, alignment: .leading)
                
                if !text.isEmpty {
                    Button {
                        text = ""
                        isFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.primary.opacity(0.2), lineWidth: 1))
            .contentShape(Capsule())
            .frame(maxWidth: 640)
            .padding(.horizontal, 20)
        }
    }
}

struct CircleButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let systemName: String
    let interactive: Bool
    let fontSize: CGFloat
    
    init(systemName: String, interactive: Bool = true, fontSize: CGFloat = 20) {
        self.systemName = systemName
        self.interactive = interactive
        self.fontSize = fontSize
    }
    
    var body: some View {
        if #available(iOS 26, *) {
            Image(systemName: systemName)
                .font(.system(size: fontSize))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .glassEffect(interactive ? .regular.interactive() : .regular)
                .padding(8)
                .contentShape(Circle())
        } else {
            Image(systemName: systemName)
                .font(.system(size: fontSize))
                .foregroundStyle(.primary)
                // Same 44pt footprint as the iOS 26 glass branch, so callers that layer a
                // scrim behind the button (manga reader top bar) get identical geometry.
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
                .padding(8)
                .contentShape(Circle())
        }
    }
}
