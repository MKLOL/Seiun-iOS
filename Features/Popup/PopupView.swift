//
//  PopupView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import UIKit
import CHoshiDicts

private struct AnkiMobileURLKey: EnvironmentKey {
    static let defaultValue: @MainActor (URL) async -> Bool = { await UIApplication.shared.open($0) }
}

extension EnvironmentValues {
    var openAnkiMobileURL: @MainActor (URL) async -> Bool {
        get { self[AnkiMobileURLKey.self] }
        set { self[AnkiMobileURLKey.self] = newValue }
    }
}

struct PopupLayout {
    let selectionRect: CGRect
    let screenSize: CGSize
    let maxWidth: CGFloat
    let maxHeight: CGFloat
    let isVertical: Bool
    let isFullWidth: Bool
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    
    private let popupPadding: CGFloat = 4
    private let screenBorderPadding: CGFloat = 6
    
    private var spaceLeft: CGFloat {
        selectionRect.minX - popupPadding
    }
    
    private var spaceRight: CGFloat {
        screenSize.width - selectionRect.maxX - popupPadding
    }
    
    private var showOnRight: Bool {
        spaceRight >= spaceLeft
    }

    /// Side placement (vertical text) is only viable when the bigger side gap can hold a
    /// readable popup. Wide bubbles, edge-flush bubbles, or zoomed pages can leave both gaps
    /// tiny or negative — falling back to above/below placement instead of rendering a sliver.
    private var useSidePlacement: Bool {
        isVertical && max(spaceLeft, spaceRight) - screenBorderPadding >= 120
    }
    
    private var spaceAbove: CGFloat {
        selectionRect.minY - topInset - popupPadding
    }
    
    private var spaceBelow: CGFloat {
        screenSize.height - bottomInset - selectionRect.maxY - popupPadding
    }
    
    private var showBelow: Bool {
        spaceBelow >= preferredHeight
    }
    
    /// iPad gets an even taller popup floor than the phone: the user wants the definition readable
    /// WITHOUT scrolling, and a phone-tuned popupHeight setting (default 170pt) is tiny on a
    /// 1210pt screen.
    var preferTallPopup = false
    var customWidth = false
    var customHeight = false
    var mangaBubbleRect: CGRect?
    var mangaGlyphRect: CGRect?
    var mangaLookupOnRight: Bool?

    /// The reader and both settings previews share the same defaults and width caps.
    @MainActor static func dictionary(selection: CGRect, screen: CGSize, config: UserConfig,
                                      style: PopupCardStyle, vertical: Bool, fullWidth: Bool, video: Bool) -> PopupLayout {
        let expanded = PopupCardGeometry.isExpandedCanvas(size: screen)
        let wideVideo = video && expanded
        let custom = style.normalized
        let width = wideVideo && config.popupWidth == 240 ? 580 : config.popupWidth
        let height = wideVideo && config.popupHeight == 170 ? 420 : config.popupHeight
        return PopupLayout(selectionRect: selection, screenSize: screen,
                           maxWidth: custom.width ?? CGFloat(width), maxHeight: custom.height ?? CGFloat(height),
                           isVertical: vertical, isFullWidth: fullWidth, preferTallPopup: expanded,
                           customWidth: custom.width != nil, customHeight: custom.height != nil)
    }

    /// There is no selection or bubble to avoid while previewing.
    var previewSize: CGSize { CGSize(width: preferredWidth, height: cappedMaxHeight) }

    // Keep the popup compact: never wider/taller than a fraction of the screen, regardless of the
    // user's configured max. A definition panel that filled most of the page was overwhelming and
    // sat on top of the surrounding art.
    private var cappedMaxWidth: CGFloat { max(1, min(maxWidth, customWidth ? max(1, screenSize.width - screenBorderPadding * 2) : screenSize.width * 0.58)) }
    private var cappedMaxHeight: CGFloat {
        let availableHeight = max(1, screenSize.height - topInset - bottomInset - screenBorderPadding * 2)
        if customHeight { return max(1, min(maxHeight, availableHeight)) }
        if preferTallPopup {
            return max(1, min(availableHeight, min(max(maxHeight, screenSize.height * 0.32), screenSize.height * 0.42)))
        }
        // The phone used to be capped at 20% of the screen with no floor, which made the cap —
        // not the user's `popupHeight` setting — the binding constraint: ~175pt on a 874pt phone,
        // enough for a headword and about two lines of gloss, so almost every lookup needed a
        // scroll. Give it the same shape as the iPad, one notch smaller: a floor so a tap is
        // readable out of the box, and a ceiling so a definition never swallows the page.
        return max(1, min(availableHeight, min(max(maxHeight, screenSize.height * 0.30), screenSize.height * 0.38)))
    }

    private var preferredWidth: CGFloat {
        if isFullWidth {
            let available = max(1, screenSize.width - screenBorderPadding * 2)
            // Keep full-width cards readable on wide unfolded Duo / iPad canvases rather than
            // stretching a narrow strip edge-to-edge across 950+ pt.
            return screenSize.width >= 600 ? min(available, 600) : available
        }

        if useSidePlacement {
            return max(1, min(max(spaceLeft, spaceRight) - screenBorderPadding, cappedMaxWidth))
        }

        return max(1, min(screenSize.width - screenBorderPadding * 2, cappedMaxWidth))
    }

    private var preferredHeight: CGFloat {
        if useSidePlacement || isFullWidth {
            return cappedMaxHeight
        }

        return max(1, min(max(spaceAbove, spaceBelow) - screenBorderPadding, cappedMaxHeight))
    }

    private var preferredPosition: CGPoint {
        let width = preferredWidth, height = preferredHeight
        var x: CGFloat
        var y: CGFloat

        if isFullWidth {
            x = screenSize.width / 2
            let minY = height / 2 + topInset + screenBorderPadding
            let maxY = screenSize.height - bottomInset - height / 2 - screenBorderPadding
            y = max(minY, maxY)
        } else {
            if useSidePlacement {
                if showOnRight {
                    x = selectionRect.maxX + popupPadding + (width / 2)
                } else {
                    x = selectionRect.minX - popupPadding - (width / 2)
                }
                x = max(width / 2, min(x, screenSize.width - width / 2))

                y = selectionRect.minY + (height / 2)
                y = max(height / 2 + screenBorderPadding + topInset, min(y, screenSize.height - bottomInset - height / 2 - screenBorderPadding))
            } else {
                x = selectionRect.minX + (width / 2)
                x = max(width / 2 + screenBorderPadding, min(x, screenSize.width - width / 2 - screenBorderPadding))

                // Sit just below the tapped word (or just above if there's no room below): close to
                // the word so it doesn't feel disconnected, but the word itself stays visible.
                if showBelow {
                    y = selectionRect.maxY + popupPadding + (height / 2)
                } else {
                    y = selectionRect.minY - popupPadding - (height / 2)
                }
                y = max(height / 2 + topInset + screenBorderPadding, min(y, screenSize.height - bottomInset - height / 2 - screenBorderPadding))
            }
        }
        return CGPoint(x: x, y: y)
    }

    private func mangaSideFrame(bubble: CGRect) -> CGRect {
        let onRight = mangaLookupOnRight ?? (bubble.midX < screenSize.width / 2)
        func availableWidth(beside anchor: CGRect) -> CGFloat {
            let room = onRight ? screenSize.width - anchor.maxX : anchor.minX
            return room - popupPadding - screenBorderPadding
        }
        let maximumWidth = min(cappedMaxWidth, max(1, screenSize.width - 2 * screenBorderPadding))
        let minimumWidth = min(120, maximumWidth)
        let usesTightLane = availableWidth(beside: bubble) < minimumWidth
        let anchor = usesTightLane ? mangaGlyphRect ?? bubble : bubble
        let midpoint = screenSize.width / 2
        let laneStart = onRight && usesTightLane ? midpoint : screenBorderPadding
        let laneEnd = !onRight && usesTightLane ? midpoint : screenSize.width - screenBorderPadding
        let width = min(maximumWidth, max(1, laneEnd - laneStart), max(minimumWidth, availableWidth(beside: anchor)))
        let height = min(cappedMaxHeight, max(1, screenSize.height - topInset - bottomInset - 2 * screenBorderPadding))
        let x = onRight ? anchor.maxX + popupPadding : anchor.minX - width - popupPadding
        let safeX = max(laneStart, min(x, laneEnd - width))
        let safeY = max(topInset + screenBorderPadding,
                        min(anchor.minY, screenSize.height - bottomInset - height - screenBorderPadding))
        return CGRect(x: safeX, y: safeY, width: width, height: height)
    }

    var frame: CGRect {
        if let mangaBubbleRect, !isFullWidth { return mangaSideFrame(bubble: mangaBubbleRect) }
        let width = preferredWidth, height = preferredHeight, center = preferredPosition
        return CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
    }

    var width: CGFloat { frame.width }
    var height: CGFloat { frame.height }
    var position: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
}

struct PopupView: View {
    @Environment(UserConfig.self) private var userConfig
    @Environment(\.podcastStudyEvent) private var podcastStudyEvent
    @Environment(\.videoMiningContext) private var videoMiningContext
    @Environment(\.openAnkiMobileURL) private var openAnkiMobileURL
    private var cardStyle: PopupCardStyle { userConfig.dictionaryCard }
    @Binding var isVisible: Bool
    let selectionData: SelectionData?
    let lookupResults: [LookupResult]
    let dictionaryStyles: [String: String]
    let screenSize: CGSize
    let isVertical: Bool
    let isFullWidth: Bool
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    let coverURL: URL?
    let documentTitle: String?
    let sentenceAudio: (@MainActor () async -> Data?)?
    var clearSelection: Bool
    var onTextSelected: ((SelectionData) async -> Int?)?
    var onTapOutside: (() -> Void)?
    var onSwipeDismiss: (() -> Void)?
    var onPause: (() -> Void)?
    var sasayakiCue: SasayakiMatch?
    var sasayakiPlayer: SasayakiPlayer?
    var wasPaused = false
    
    @State private var contentReady = false
    @State private var content: String = ""
    @State private var lookupEntries: [[String: Any]] = []
    @State private var sasayakiBarHeight: CGFloat = 0
    
    init(
        userConfig: UserConfig,
        isVisible: Binding<Bool>,
        selectionData: SelectionData?,
        lookupResults: [LookupResult],
        dictionaryStyles: [String: String],
        screenSize: CGSize,
        isVertical: Bool,
        isFullWidth: Bool,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0,
        coverURL: URL?,
        documentTitle: String?,
        sentenceAudio: (@MainActor () async -> Data?)? = nil,
        clearSelection: Bool,
        onTextSelected: ((SelectionData) async -> Int?)? = nil,
        onTapOutside: (() -> Void)? = nil,
        onSwipeDismiss: (() -> Void)? = nil,
        onPause: (() -> Void)? = nil,
        sasayakiCue: SasayakiMatch? = nil,
        sasayakiPlayer: SasayakiPlayer? = nil,
        wasPaused: Bool = false
    ) {
        _isVisible = isVisible
        self.selectionData = selectionData
        self.lookupResults = lookupResults
        self.dictionaryStyles = dictionaryStyles
        self.screenSize = screenSize
        self.isVertical = isVertical
        self.isFullWidth = isFullWidth
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.coverURL = coverURL
        self.documentTitle = documentTitle
        self.sentenceAudio = sentenceAudio
        self.clearSelection = clearSelection
        self.onTextSelected = onTextSelected
        self.onTapOutside = onTapOutside
        self.onSwipeDismiss = onSwipeDismiss
        self.onPause = onPause
        self.sasayakiCue = sasayakiCue
        self.sasayakiPlayer = sasayakiPlayer
        self.wasPaused = wasPaused
        
        let cache = Self.buildContent(lookupResults: lookupResults, userConfig: userConfig)
        _content = State(initialValue: cache.content)
        _lookupEntries = State(initialValue: cache.lookupEntries)
    }
    
    private var layout: CGRect? {
        guard let selectionData else {
            return nil
        }
        
        var result = PopupLayout.dictionary(
            selection: selectionData.rect, screen: screenSize, config: userConfig,
            style: cardStyle, vertical: isVertical, fullWidth: isFullWidth, video: videoMiningContext != nil
        )
        result.topInset = topInset
        result.bottomInset = bottomInset
        result.mangaBubbleRect = selectionData.mangaBubbleRect
        result.mangaGlyphRect = selectionData.mangaGlyphRect
        result.mangaLookupOnRight = selectionData.mangaLookupOnRight

        let frame = result.frame
        guard frame.width.isFinite,
              frame.height.isFinite,
              frame.midX.isFinite,
              frame.midY.isFinite else {
            return nil
        }
        
        return frame
    }
    
    @ViewBuilder
    private func sasayakiControls(for cue: SasayakiMatch, player: SasayakiPlayer) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                Button {
                    Task { @MainActor in
                        await WordAudioPlayer.shared.stop()
                        player.playCue(from: cue, stop: true)
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                
                Button {
                    Task { @MainActor in
                        await WordAudioPlayer.shared.stop()
                        if wasPaused {
                            onPause?()
                        } else {
                            player.togglePlayback()
                        }
                    }
                } label: {
                    Image(systemName: player.isPlaying || wasPaused ? "pause.fill" : "play.fill")
                }
                
                Button {
                    Task { @MainActor in
                        await WordAudioPlayer.shared.stop()
                        player.playCue(from: cue, stop: false)
                        onSwipeDismiss?()
                    }
                } label: {
                    Image(systemName: "forward.frame")
                }
                .disabled(CardInProgress.shared.holdsLookup)
            }
            .font(.body)
            .foregroundStyle(.secondary)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            Divider()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
            sasayakiBarHeight = $0
        }
    }
    
    var body: some View {
        popupBody.transaction { transaction in
            // A newly selected word must be readable on its first displayed card frame.
            // The reader's ambient animation otherwise blurs the whole GlassEffectContainer.
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    @ViewBuilder private var popupBody: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer {
                if isVisible, let selectionData, let layout, !content.isEmpty {
                    VStack(spacing: 0) {
                        if let cue = sasayakiCue, let player = sasayakiPlayer, player.hasAudio {
                            sasayakiControls(for: cue, player: player)
                        }
                        PopupWebView(
                            content: content,
                            position: CGPoint(x: layout.minX, y: layout.minY + sasayakiBarHeight),
                            clearSelection: clearSelection,
                            dictionaryStyles: dictionaryStyles,
                            lookupEntries: lookupEntries,
                            cardStyle: cardStyle,
                            onFirstContent: { contentReady = true },
                            onMine: { content in
                                await mineEntry(content: content, sentence: selectionData.sentence)
                            },
                            onPronounce: recordPronunciation,
                            onLookupRedirect: redirectLookup,
                            onTextSelected: onTextSelected,
                            onTapOutside: onTapOutside,
                            onSwipeDismiss: onSwipeDismiss
                        )
                    }
                    .frame(width: max(1, layout.width), height: max(1, layout.height))
                    .reportsLookupPopupBounds()
                    .glassEffect(.regular, in: .rect(cornerRadius: 8))
                    .opacity(contentReady ? 1 : 0)
                    .allowsHitTesting(contentReady)
                    .position(x: layout.midX, y: layout.midY)
                    .onDisappear { contentReady = false }
                    .transition(.identity)
                }
            }
        } else {
            Group {
                if isVisible, let selectionData, let layout, !content.isEmpty {
                    VStack(spacing: 0) {
                        if let cue = sasayakiCue, let player = sasayakiPlayer, player.hasAudio {
                            sasayakiControls(for: cue, player: player)
                        }
                        PopupWebView(
                            content: content,
                            position: CGPoint(x: layout.minX, y: layout.minY + sasayakiBarHeight),
                            clearSelection: clearSelection,
                            dictionaryStyles: dictionaryStyles,
                            lookupEntries: lookupEntries,
                            cardStyle: cardStyle,
                            onFirstContent: { contentReady = true },
                            onMine: { content in
                                await mineEntry(content: content, sentence: selectionData.sentence)
                            },
                            onPronounce: recordPronunciation,
                            onLookupRedirect: redirectLookup,
                            onTextSelected: onTextSelected,
                            onTapOutside: onTapOutside,
                            onSwipeDismiss: onSwipeDismiss
                        )
                    }
                    .frame(width: max(1, layout.width), height: max(1, layout.height))
                    .reportsLookupPopupBounds()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.2), lineWidth: 1))
                    .opacity(contentReady ? 1 : 0)
                    .allowsHitTesting(contentReady)
                    .position(x: layout.midX, y: layout.midY)
                    .onDisappear { contentReady = false }
                    .transition(.identity)
                }
            }
        }
    }
    
    /// Runs the dictionary lookup for an in-popup redirect (tapping a redirect/related/inflected
    /// term inside the glossary) and returns the converted entry dictionaries. Reuses the same
    /// ``LookupEngine`` + ``entryDict(from:)`` pipeline as the initial popup render so the redirected
    /// content is rendered identically by popup.js in place.
    private func redirectLookup(query: String) async -> [[String: Any]] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }
        videoMiningContext?.record(.dictionaryTap, source: "redirect")
        podcastStudyEvent?(.dictionaryTap, "redirect")
        let snapshot = await LookupEngine.shared.lookupAsync(
            trimmed,
            maxResults: userConfig.maxResults,
            scanLength: trimmed.unicodeScalars.count
        )
        guard !Task.isCancelled else { return [] }
        return snapshot.results.map { PopupView.entryDict(from: $0) }
    }

    private func recordPronunciation(automatic: Bool) {
        podcastStudyEvent?(.pronunciation, automatic ? "automatic" : "button")
        videoMiningContext?.record(.pronunciation, source: automatic ? "automatic" : "button")
    }

    private func mineEntry(content: [String: String], sentence: String) async -> MinedCard {
        let destination = AnkiManager.shared.popupSettings
        let source = videoMiningContext
        let channel = destination.flags["useAnkiConnect"] == true ? "connect" : "mobile"
        let podcastEvent = podcastStudyEvent
        podcastEvent?(.cardAttempt, channel)
        source?.record(.cardAttempt, source: channel)
        // The popup can change while the frame or audio is being prepared.
        // Keep failed preparations distinguishable from failed Anki handoffs.
        var attemptedHandoff = false
        defer {
            if !attemptedHandoff {
                let reason = Task.isCancelled ? "cancelled" : "preparation"
                source?.record(.cardFailure, source: reason)
                podcastEvent?(.cardFailure, reason)
            }
        }
        let video = await source?.prepare(includePicture: AnkiManager.shared.needsVideoPicture)
        guard source == nil || video != nil else { return MinedCard() }
        var sasayakiAudioData: Data?, lacksSentence = false
        if AnkiManager.shared.needsSasayakiAudio, let sentenceAudio {
            sasayakiAudioData = await sentenceAudio()
            lacksSentence = sasayakiAudioData == nil
        } else if AnkiManager.shared.needsSasayakiAudio, let cue = sasayakiCue, let player = sasayakiPlayer, player.hasAudio {
            sasayakiAudioData = await player.cueSentenceAudio(cue, sentence: sentence)
            lacksSentence = sasayakiAudioData == nil
        }
        guard !Task.isCancelled, source?.isCurrent != false,
              destination == AnkiManager.shared.popupSettings else { return MinedCard() }
        
        attemptedHandoff = true
        var card = await AnkiManager.shared.addNote(
            content: content,
            context: MiningContext(
                sentence: video?.sentence ?? sentence,
                documentTitle: documentTitle,
                coverURL: coverURL,
                sasayakiAudioData: sasayakiAudioData,
                video: video
            ),
            isSourceCurrent: { source?.isCurrent != false },
            openAnkiMobile: { url in
                guard let source else { return await openAnkiMobileURL(url) }
                return await source.openAnkiMobile { await openAnkiMobileURL(url) }
            }
        )
        let event: MediaEpisodeEvent = card.status == .unconfirmed ? .cardFailure : .cardSent
        source?.record(event, source: channel)
        podcastEvent?(event, channel)
        if lacksSentence { card.lacksAudio = true }
        return card
    }
    
    /// Converts a single ``LookupResult`` into the JS entry dictionary consumed by popup.js.
    /// Shared by the initial popup render and the in-popup redirect lookup pipeline so both
    /// paths produce identical entry shapes (see ``PopupWebView`` `lookupRedirect`).
    static func entryDict(from result: LookupResult) -> [String: Any] {
        DictionaryEntry.entryDict(from: result)
    }

    private static func buildContent(lookupResults: [LookupResult], userConfig: UserConfig) -> (content: String, lookupEntries: [[String: Any]]) {
        let entries = lookupResults.map { entryDict(from: $0) }
        let collapsedDictionaries = userConfig.collapseMode == .custom
        ? ((try? JSONEncoder().encode(DictionaryManager.shared.collapsedDictionaries))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]") : "[]"
        let audioSources = (try? JSONEncoder().encode(userConfig.enabledAudioSources))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let customCSS = (try? JSONSerialization.data(withJSONObject: userConfig.customCSS, options: .fragmentsAllowed))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        
        let content = """
        <script>
            window.collapseMode = "\(userConfig.collapseMode.rawValue)";
            window.expandFirstDictionary = \(userConfig.expandFirstDictionary);
            window.collapsedDictionaries = \(collapsedDictionaries);
            window.compactGlossaries = \(userConfig.compactGlossaries);
            window.showExpressionTags = \(userConfig.showExpressionTags);
            window.harmonicFrequency = \(userConfig.harmonicFrequency);
            window.deduplicatePitchAccents = \(userConfig.deduplicatePitchAccents);
            window.compactPitchAccents = \(userConfig.compactPitchAccents);
            window.audioSources = \(audioSources);
            window.audioEnableAutoplay = \(userConfig.audioEnableAutoplay);
            window.audioPlaybackMode = "\(userConfig.audioPlaybackMode.rawValue)";
            window.needsAudio = \(AnkiManager.shared.needsAudio);
            window.allowDupes = \(AnkiManager.shared.allowDupes);
            window.canMine = \(AnkiManager.shared.canAddNotes);
            window.useAnkiConnect = \(AnkiManager.shared.useAnkiConnect);
            window.embedMedia = \(AnkiManager.shared.embedMedia);
            window.compactGlossariesAnki = \(AnkiManager.shared.compactGlossaries);
            window.customCSS = \(customCSS);
            window.swipeThreshold = \(userConfig.popupSwipeToDismiss ? userConfig.popupSwipeThreshold : 0);
        </script>
        <div id="entries-container"></div>
        """
        
        return (content, entries)
    }
}
