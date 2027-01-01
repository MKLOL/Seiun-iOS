//
//  AppearanceView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import UniformTypeIdentifiers

struct AppearanceView: View {
    let userConfig: UserConfig
    let showDismiss: Bool
    /// Native transcript rows share reader fonts and readings, without pagination-only controls.
    var textOnly = false
    @Environment(\.dismiss) var dismiss
    @State private var isImportingFont = false
    @State private var importedFonts: [String] = []
    @State private var downloadingFont: String? = nil
    @State private var showingDeleteConfirmation = false
    @State private var fontToDelete: String? = nil
    @State private var fontError: String?
    
    var body: some View {
        if showDismiss {
            NavigationStack { settings }
        } else {
            settings
        }
    }

    /// Keep related destinations on the presenting stack when Settings pushed us.
    private var settings: some View {
        @Bindable var userConfig = userConfig
        let fontSelection = Binding<String>(
            get: { userConfig.selectedFont },
            set: { newFont in
                guard downloadingFont == nil else { return }
                
                guard FontManager.downloadableFonts.contains(newFont),
                      !FontManager.shared.hasDownloadedFont(name: newFont) else {
                    userConfig.selectedFont = newFont
                    return
                }
                
                downloadingFont = newFont
            }
        )
        return List {
            Section("Text") {
                if !textOnly {
                    choice("Text Orientation", selection: $userConfig.verticalWriting,
                           first: "Vertical", second: "Horizontal")
                }

                HStack {
                    Picker("Font", selection: fontSelection) {
                        ForEach(FontManager.defaultFonts, id: \.self) { font in
                            Text(font).tag(font)
                        }
                        ForEach(FontManager.downloadableFonts, id: \.self) { font in
                            Text(font).tag(font)
                        }
                        ForEach(importedFonts, id: \.self) { font in
                            Text(font).tag(font)
                        }
                    }
                    .disabled(downloadingFont != nil)

                    if !FontManager.shared.isDefaultFont(name: userConfig.selectedFont) {
                        Button {
                            fontToDelete = userConfig.selectedFont
                            showingDeleteConfirmation = true
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.red)
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete this font")
                        .confirmationDialog("", isPresented: $showingDeleteConfirmation, titleVisibility: .hidden) {
                            Button("Delete", role: .destructive) {
                                if let fontName = fontToDelete {
                                    do {
                                        try FontManager.shared.deleteFont(name: fontName)
                                        if userConfig.selectedFont == fontName {
                                            userConfig.selectedFont = FontManager.defaultFonts[0]
                                        }
                                        importedFonts.removeAll { $0 == fontName }
                                    } catch {
                                        fontError = "Couldn’t delete the font. Try again."
                                    }
                                }
                            }
                        } message: {
                            if let fontName = fontToDelete {
                                Text("Delete \"\(fontName)\"?")
                            }
                        }
                    }

                    if downloadingFont != nil {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                Button {
                    isImportingFont = true
                } label: {
                    Text("Import Font")
                }
                .fileImporter(
                    isPresented: $isImportingFont,
                    allowedContentTypes: [.font],
                    onCompletion: { result in
                        do {
                            let url = try result.get()
                            try FontManager.shared.importFont(from: url)
                            importedFonts = try FontManager.shared.storedFonts().map { $0.deletingPathExtension().lastPathComponent }
                        } catch is CancellationError {
                            return
                        } catch let error as CocoaError where error.code == .userCancelled {
                            return
                        } catch {
                            fontError = "Couldn’t import the font. Check the file and try again."
                        }
                    }
                )

                HStack {
                    Text("Font Size")
                    Spacer()
                    Text("\(userConfig.fontSize)")
                        .fontWeight(.semibold)
                    Stepper("Font Size", value: $userConfig.fontSize, in: 16...40)
                        .labelsHidden()
                        .accessibilityValue("\(userConfig.fontSize)")
                }

                Toggle("Hide Furigana", isOn: $userConfig.readerHideFurigana)

                if !textOnly {
                    Toggle("Sentence translations", isOn: $userConfig.readerShowSentenceTranslations)
                }
            }

            if !textOnly {
                Section("Layout") {
                    choice("Mode", selection: $userConfig.continuousMode, first: "Paginated", second: "Continuous", firstIsOn: false)

                    if userConfig.continuousMode {
                        VStack {
                            let value = Text("\(userConfig.chapterSwipeDistance)")
                            HStack {
                                Text("Chapter Swipe Distance")
                                Spacer()
                                value
                                    .fontWeight(.semibold)
                            }
                            Slider(value: .init(
                                get: { Double(userConfig.chapterSwipeDistance) },
                                set: { userConfig.chapterSwipeDistance = Int($0) }
                            ), in: 10...60, step: 5)
                                .accessibilityLabel("Chapter Swipe Distance")
                                .accessibilityValue(value)
                        }
                    }

                    HStack {
                        Text("Horizontal Padding")
                        Spacer()
                        Text("\(userConfig.horizontalPadding)%")
                            .fontWeight(.semibold)
                        Stepper("Horizontal Padding", value: $userConfig.horizontalPadding, in: 0...50, step: 1)
                            .labelsHidden()
                            .accessibilityValue("\(userConfig.horizontalPadding)%")
                    }

                    HStack {
                        Text("Vertical Padding")
                        Spacer()
                        Text("\(userConfig.verticalPadding)%")
                            .fontWeight(.semibold)
                        Stepper("Vertical Padding", value: $userConfig.verticalPadding, in: 0...50, step: 1)
                            .labelsHidden()
                            .accessibilityValue("\(userConfig.verticalPadding)%")
                    }

                    Toggle("Avoid Page Break", isOn: $userConfig.avoidPageBreak)

                    Toggle("Justify Text", isOn: $userConfig.justifyText)

                    Toggle("Blur Images", isOn: $userConfig.blurImages)

                    Toggle("Advanced", isOn: $userConfig.layoutAdvanced)
                    if userConfig.layoutAdvanced {
                        VStack {
                            let value = Text("\(userConfig.lineHeight, specifier: "%.2f")")
                            HStack {
                                Text("Line Height")
                                Spacer()
                                value
                                    .fontWeight(.semibold)
                            }
                            Slider(value: $userConfig.lineHeight, in: 1.0...2.5, step: 0.05)
                                .accessibilityLabel("Line Height")
                                .accessibilityValue(value)
                        }
                        VStack {
                            let value = Text("\(Int(userConfig.characterSpacing))%")
                            HStack {
                                Text("Character Spacing")
                                Spacer()
                                value
                                    .fontWeight(.semibold)
                            }
                            Slider(value: $userConfig.characterSpacing, in: -10...10, step: 1)
                                .accessibilityLabel("Character Spacing")
                                .accessibilityValue(value)
                        }
                        VStack {
                            let value = Text("\(userConfig.paragraphSpacing, specifier: "%.1f")em")
                            HStack {
                                Text("Paragraph Spacing")
                                Spacer()
                                value
                                    .fontWeight(.semibold)
                            }
                            Slider(value: $userConfig.paragraphSpacing, in: 0...3, step: 0.1)
                                .accessibilityLabel("Paragraph Spacing")
                                .accessibilityValue(value)
                        }
                    }
                }

                Section("Display") {
                    Toggle("Show Title", isOn: $userConfig.readerShowTitle)
                    Toggle("Show Character Count", isOn: $userConfig.readerShowCharacters)
                    Toggle("Show Percentage", isOn: $userConfig.readerShowPercentage)

                    if userConfig.readerShowCharacters || userConfig.readerShowPercentage {
                        Toggle("Always Show Progress", isOn: $userConfig.readerAlwaysShowProgress)
                    }

                    if (userConfig.readerShowCharacters || userConfig.readerShowPercentage) && !userConfig.readerAlwaysShowProgress {
                        choice("Progress Position", selection: $userConfig.readerShowProgressTop, first: "Top", second: "Bottom")
                    }

                    if userConfig.enableStatistics {
                        Toggle("Show Statistics Toggle", isOn: $userConfig.readerShowStatisticsToggle)
                        Toggle("Show Reading Speed", isOn: $userConfig.readerShowReadingSpeed)
                        Toggle("Show Reading Time", isOn: $userConfig.readerShowReadingTime)
                    }

                    if userConfig.enableSasayaki {
                        Toggle("Show Sasayaki Toggle", isOn: $userConfig.readerShowSasayakiToggle)
                    }
                }

                Section("Page turning") {
                    Toggle("Disable page-turn animation", isOn: $userConfig.disablePageTurnAnimation)
                }

                Section("Related settings") {
                    NavigationLink("App & reading") { AppReadingSettingsView(userConfig: userConfig) }
                    NavigationLink("Popup Cards") { PopupCardsView(userConfig: userConfig) }
                    NavigationLink("Sasayaki") { SasayakiSettingsView() }
                }
            }
        }
        .seiunSettingsScreen()
        .navigationTitle(textOnly ? "Transcript text" : "EPUB")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showDismiss {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel(textOnly ? "Close transcript text settings" : "Close EPUB settings")
                    .accessibilityIdentifier("close-reader-settings")
                }
            }
        }
        .task(id: downloadingFont) {
            guard let name = downloadingFont else { return }
            let outcome = await userConfig.fontSelection.select(name, download: FontManager.downloadFont) {
                userConfig.selectedFont = $0
            }
            guard !Task.isCancelled else { return }
            downloadingFont = nil
            if outcome == .failed { fontError = "Couldn’t download the font. Try again later." }
        }
        .onDisappear { downloadingFont = nil }
        .alert("Font unavailable", isPresented: Binding(
            get: { fontError != nil }, set: { if !$0 { fontError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(fontError ?? "") }
        .onAppear {
            importedFonts = (try? FontManager.shared.storedFonts())?.map { $0.deletingPathExtension().lastPathComponent } ?? []
        }
    }

    /// Use a native menu if both segment labels and the row title cannot fit.
    private func choice(_ title: LocalizedStringKey, selection: Binding<Bool>,
                        first: LocalizedStringKey, second: LocalizedStringKey, firstIsOn: Bool = true) -> some View {
        let picker = Picker(title, selection: selection) {
            Text(first).tag(firstIsOn)
            Text(second).tag(!firstIsOn)
        }
        return ViewThatFits(in: .horizontal) {
            HStack {
                Text(title).fixedSize()
                Spacer()
                picker.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            picker.pickerStyle(.menu)
        }
    }
}
