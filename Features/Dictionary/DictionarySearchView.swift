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
    @State private var submittedQuery = ""
    @State private var submission = 0
    @State private var displayedSearch: Search?
    private var lastQuery: String { displayedSearch?.word ?? "" }
    /// Identifies the page that shows the current results. A page loads its HTML once, so it
    /// must be replaced in the same update that sets its content, never before the lookup.
    @State private var resultsPage = 0
    @State private var renderedSettings: ResultSettings?
    @State private var content: String = ""
    @State private var dictionaryStyles: [String: String] = [:]
    @State private var lookupEntries: [[String: Any]] = []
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
        let search = currentSearch
        GeometryReader { geometry in
            let pageID = resultsPage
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
                        guard !Task.isCancelled, pageID == resultsPage else { return nil }
                        closePopups()
                        return await handleTextSelection($0)
                    },
                    onTapOutside: {
                        if pageID == resultsPage { closePopups() }
                    }
                )
                .id(pageID)

                NativeDictionaryPopupStack(
                    userConfig: userConfig, popups: $popups, screenSize: geometry.size,
                    topInset: max(geometry.safeAreaInsets.top, UIApplication.topSafeArea + searchBarInset),
                    bottomInset: max(geometry.safeAreaInsets.bottom, max(UIApplication.bottomSafeArea, 30) + tabBarInset),
                    onTextSelected: handleTextSelection,
                    onDismiss: { clearSelection.toggle(); closePopups() },
                    onCloseChildren: closeChildPopups
                )
            }
            .onChange(of: geometry.size) { oldSize, newSize in
                if oldSize != .zero && oldSize != newSize {
                    clearSelection.toggle()
                    closePopups()
                }
            }
            .overlay(alignment: .top) {
                if !content.isEmpty {
                    LinearGradient(colors: [Color(.systemBackground), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: max(geometry.safeAreaInsets.top, UIApplication.topSafeArea + 50))
                        .allowsHitTesting(false)
                }
            }
        }
        // Typed searches and their stacked definitions stay local until the reader taps Add.
        .environment(\.localAnkiDuplicateChecks, true)
        .ignoresSafeArea()
        .seiunBackground()
        .overlay { if content.isEmpty { emptyPage.tint(Color.seiunAccent) } }
        .safeAreaInset(edge: .top) {
            DictionarySearchBar(text: $query, isFocused: $searchFocused, onSubmit: submit)
                .tint(Color.seiunAccent)
        }
        .onChange(of: shouldFocus) {
            searchFocused = true
        }
        .onDisappear { closePopups() }
        .onChange(of: resultSettings) { _, settings in refreshResultIfNeeded(settings) }
        .onChange(of: CardInProgress.shared.holdsLookup) { _, held in
            if !held { refreshResultIfNeeded(resultSettings) }
        }
        .task(id: search) { await runLookup(search) }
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
                submit()
            }
            if initialAutofocus || didInitialQuery {
                searchFocused = false
                Task { @MainActor in
                    searchFocused = true
                }
            } else {
                searchFocused = false
            }
            didInitialQuery = true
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
                    .seiunProminentButton()
                    .accessibilityIdentifier("dictionary-search-install")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dictionary-search-empty")
    }

    /// The editor can contain a different, unsubmitted word when the reader changes dictionaries.
    /// A new explicit submission of the same word still starts a fresh search.
    private struct Search: Equatable {
        let word: String
        let submission, revision, maxResults, scanLength: Int
    }

    private var currentSearch: Search? {
        // While the page is still gathering an Anki card's audio, replacing it
        // would discard the draft. Returning nil suspends the lookup task. When
        // the hold ends SwiftUI runs the latest submission, including a clear.
        guard !CardInProgress.shared.holdsLookup, !submittedQuery.isEmpty || displayedSearch != nil else { return nil }
        return Search(word: submittedQuery, submission: submission, revision: DictionaryManager.shared.lookupRevision,
                      maxResults: userConfig.maxResults, scanLength: userConfig.scanLength)
    }

    private func submit() {
        closePopups()
        submittedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        submission &+= 1
    }

    private func runLookup(_ search: Search?) async {
        guard !Task.isCancelled, let search, displayedSearch != search, search == currentSearch else { return }
        if search.word.isEmpty {
            closePopups()
            displayedSearch = nil
            showNothing()
            return
        }
        let refreshing = displayedSearch?.submission == search.submission
        let snapshot = await LookupEngine.shared.lookupAsync(search.word, maxResults: search.maxResults, scanLength: search.scanLength)
        guard !Task.isCancelled, search == currentSearch else { return }
        closePopups()
        displayedSearch = search
        let results = snapshot.results
        if results.isEmpty {
            showNothing()
            return
        }
        
        dictionaryStyles = snapshot.styles
        lookupEntries = results.map { PopupView.entryDict(from: $0) }
        renderResult(resultSettings, refreshing: refreshing)
    }
    
    private func showNothing() {
        content = ""
        renderedSettings = nil
        lookupEntries = []
        dictionaryStyles = [:]
        resultsPage += 1
    }
    
    @State private var lookupGeneration = 0
    private func handleTextSelection(_ selection: SelectionData) async -> Int? {
        guard !Task.isCancelled else { return nil }
        lookupGeneration += 1
        let generation = lookupGeneration
        let pageID = resultsPage
        let snapshot = await LookupEngine.shared.lookupTapAsync(
            selection.text, maxResults: userConfig.maxResults, scanLength: userConfig.scanLength,
            precedingText: selection.precedingText
        )
        guard !Task.isCancelled, lookupGeneration == generation, pageID == resultsPage,
              let firstResult = snapshot.results.first else { return nil }
        popups.append(PopupItem(
            showPopup: true, currentSelection: selection, lookupResults: snapshot.results,
            dictionaryStyles: snapshot.styles, isVertical: false, isFullWidth: false, clearSelection: false
        ))
        return cxxStringToSwift(firstResult.matched).unicodeScalars.count
    }

    private func closePopups() {
        // The draft may also belong to a nested definition while the keyboard changes size.
        guard !CardInProgress.shared.holdsLookup else { return }
        lookupGeneration += 1
        popups.removeAll()
    }

    private func closeChildPopups(parent: Int) {
        guard popups.indices.contains(parent) else { return }
        lookupGeneration += 1
        popups = Array(popups.prefix(parent + 1))
    }

    /// Preferences baked into the result HTML require a new document.
    /// PopupWebView updates Anki in place, preserving nested lookups and scroll position.
    private struct ResultSettings: Equatable {
        let audioSources: [String]
        let audioEnableAutoplay: Bool
        let audioPlaybackMode: String
        let collapseMode: CollapseMode
        let expandFirstDictionary: Bool
        let collapsedDictionaries: Set<String>
        let compactGlossaries, showExpressionTags, harmonicFrequency: Bool
        let deduplicatePitchAccents, compactPitchAccents: Bool
        let customCSS: String
    }

    private var resultSettings: ResultSettings {
        ResultSettings(
            audioSources: userConfig.enabledAudioSources,
            audioEnableAutoplay: userConfig.audioEnableAutoplay, audioPlaybackMode: userConfig.audioPlaybackMode.rawValue,
            collapseMode: userConfig.collapseMode, expandFirstDictionary: userConfig.expandFirstDictionary,
            collapsedDictionaries: userConfig.collapseMode == .custom ? DictionaryManager.shared.collapsedDictionaries : [],
            compactGlossaries: userConfig.compactGlossaries, showExpressionTags: userConfig.showExpressionTags,
            harmonicFrequency: userConfig.harmonicFrequency, deduplicatePitchAccents: userConfig.deduplicatePitchAccents,
            compactPitchAccents: userConfig.compactPitchAccents, customCSS: userConfig.customCSS
        )
    }

    private func refreshResultIfNeeded(_ settings: ResultSettings) {
        guard !lookupEntries.isEmpty, settings != renderedSettings, displayedSearch == currentSearch else { return }
        if !popups.isEmpty { closePopups() }
        // Preserve the submitted word even if the search field contains a newer, unsent edit.
        renderResult(settings, refreshing: true)
    }

    private func renderResult(_ settings: ResultSettings, refreshing: Bool) {
        let collapsedDictionaries = (try? JSONEncoder().encode(settings.collapsedDictionaries))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let audioSources = (try? JSONEncoder().encode(settings.audioSources))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let customCSS = (try? JSONSerialization.data(withJSONObject: settings.customCSS, options: .fragmentsAllowed))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""

        // Hoist every interpolated value into a typed local so the large multiline string literal
        // type-checks trivially. Mixed Bool/String/enum interpolations inside one big literal are
        // exactly the kind of expression that can trip "unable to type-check in reasonable time" and
        // cascade into spurious CHoshiDicts `String(...)` interop errors elsewhere in the file.
        let collapseMode: String = settings.collapseMode.rawValue
        let expandFirstDictionary: Bool = settings.expandFirstDictionary
        let compactGlossaries: Bool = settings.compactGlossaries
        let showExpressionTags: Bool = settings.showExpressionTags
        let harmonicFrequency: Bool = settings.harmonicFrequency
        let deduplicatePitchAccents: Bool = settings.deduplicatePitchAccents
        let compactPitchAccents: Bool = settings.compactPitchAccents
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
    @State private var hasMarkedText = false
    @State private var clearRevision = 0

    private func clear() {
        text = ""
        hasMarkedText = false
        clearRevision &+= 1
        isFocused = true
        // Clear submits an empty query through the same cancellation and
        // Anki-draft checks as Search. Ordinary edits remain unsubmitted.
        onSubmit()
    }
    
    var body: some View {
        if #available(iOS 26, *) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)
                
                CustomSearchField(searchText: $text, isFocused: $isFocused, hasMarkedText: $hasMarkedText,
                                  clearRevision: clearRevision, onSubmit: onSubmit)
                    .frame(maxWidth: .infinity, alignment: .leading)
                
                if !text.isEmpty || hasMarkedText {
                    Button(action: clear) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Clear search")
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
                
                CustomSearchField(searchText: $text, isFocused: $isFocused, hasMarkedText: $hasMarkedText,
                                  clearRevision: clearRevision, onSubmit: onSubmit)
                    .frame(maxWidth: .infinity, alignment: .leading)
                
                if !text.isEmpty || hasMarkedText {
                    Button(action: clear) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Clear search")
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
                // Keep the same footprint as the iOS 26 glass branch.
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
                .padding(8)
                .contentShape(Circle())
        }
    }
}
