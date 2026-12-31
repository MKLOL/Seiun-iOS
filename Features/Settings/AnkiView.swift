//
//  AnkiView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import UniformTypeIdentifiers

struct AnkiView: View {
    @State private var ankiManager = AnkiManager.shared
    @State private var dictionaryManager = DictionaryManager.shared
    @State private var isImporting = false
    @State private var confirmFetch = false
    
    private var availableHandlebars: [String] {
        var options = Handlebars.allCases.map(\.rawValue)
        for dict in dictionaryManager.termDictionaries {
            options.append("\(Handlebars.singleGlossaryPrefix)\(dict.index.title)}")
        }
        return options
    }
    
    var body: some View {
        List {
            if AnkiManager.runsOnMac && (!ankiManager.useAnkiConnect || !ankiManager.isConnected) {
                MacAnkiSetup(anki: ankiManager)
            }
            Section {
                if ankiManager.useAnkiConnect && !ankiManager.isConnected {
                    if !ankiManager.offersLocalSetup {
                        Button("Connect and fetch decks") {
                            Task { await ankiManager.fetchAnkiConnect() }
                        }
                        .disabled(ankiManager.isConnecting)
                    }
                } else {
                    Button(ankiManager.useAnkiConnect ? "Fetch decks and models from Anki" : "Fetch decks and models from AnkiMobile") {
                        confirmFetch = true
                    }
                    .disabled(ankiManager.isConnecting)
                }
                NavigationLink("AnkiConnect settings") { AnkiConnectView() }
            } footer: {
                if ankiManager.useAnkiConnect {
                    AnkiConnectionStatus(anki: ankiManager)
                    if AnkiManager.runsOnMac && ankiManager.isConnected {
                        Text("Cards go to the profile currently open in Anki. Fetch decks and models again after switching profiles.")
                    }
                } else if !ankiManager.isConnected {
                    Text("Use AnkiMobile or connect to Anki on a computer with AnkiConnect.")
                }
            }

            if ankiManager.isConnected {
                Section {
                    Picker("Deck", selection: Binding(
                        get: { ankiManager.selectedDeck }, set: { ankiManager.selectDeck($0) })) {
                        if ankiManager.selectedDeck == nil {
                            Text("Choose a deck").tag(nil as String?)
                        }
                        ForEach(ankiManager.availableDecks, id: \.self) { deck in
                            Text(deck).tag(deck as String?)
                        }
                    }
                    
                    Picker("Model", selection: Binding(
                        get: { ankiManager.selectedNoteType }, set: { ankiManager.selectModel($0) })) {
                        if ankiManager.selectedNoteType == nil {
                            Text("Choose a model").tag(nil as String?)
                        }
                        ForEach(ankiManager.availableNoteTypes) { noteType in
                            Text(noteType.name).tag(noteType.name as String?)
                        }
                    }
                    if let suggested = ankiManager.suggestedModel {
                        Button("Use \(suggested)") { ankiManager.selectModel(suggested) }
                    }
                    
                    if !ankiManager.useAnkiConnect {
                        if ankiManager.isImportingBackup {
                            ProgressView("Importing Anki backup…")
                        } else {
                            Button("Import Anki Backup (Stored Words: \(ankiManager.savedWords.count.formatted(.number.grouping(.never))))") {
                                isImporting = true
                            }
                        }
                    }
                } header: {
                    Text("Config")
                } footer: {
                    if let previous = ankiManager.mappingHistory.missingDeck {
                        Text("Your previous deck, \(previous), was missing on refresh. Choose a deck to resume adding cards.")
                    }
                    if !ankiManager.useAnkiConnect {
                        Text("Importing a .colpkg/.apkg backup from Anki will allow Seiun to check for duplicates immediately. It's recommended to do this periodically to reduce drift.")
                    }
                }
                
                Section {
                    Toggle("Allow Duplicates", isOn: $ankiManager.allowDupes)
                        .onChange(of: ankiManager.allowDupes) { _, _ in ankiManager.save() }
                    
                    Toggle("Compact Glossaries", isOn: $ankiManager.compactGlossaries)
                        .onChange(of: ankiManager.compactGlossaries) { _, _ in ankiManager.save() }
                    
                    if !ankiManager.useAnkiConnect {
                        Toggle("Embed Dictionary Media", isOn: $ankiManager.embedMedia)
                            .onChange(of: ankiManager.embedMedia) { _, _ in ankiManager.save() }
                    }
                } header: {
                    Text("Settings")
                } footer: {
                    if !ankiManager.useAnkiConnect {
                        Text("Embedding media will increase size of glossaries (AnkiMobile).")
                    }
                }
            }
            
            if ankiManager.isConnected,
               let typeName = ankiManager.selectedNoteType,
               let noteType = ankiManager.availableNoteTypes.first(where: { $0.name == typeName }) {
                Section("Video screenshots") {
                    if ankiManager.needsVideoPicture {
                        Label("Include the paused frame", systemImage: "film")
                        Text("The image follows your video crop and excludes subtitles, the dictionary and player controls.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        if let field = noteType.fields.first(where: {
                            AnkiFieldMapper.role($0) == "Picture" &&
                            (ankiManager.fieldMappings[$0]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                        }) {
                            Button("Use \(field) for video screenshots") {
                                ankiManager.editField(field, value: Handlebars.videoScreenshot.rawValue)
                                ankiManager.save()
                            }
                        }
                        Text(ankiManager.useAnkiConnect
                             ? "Add {video-screenshot} to a field on the back of the card."
                             : "Choose a note type with an image field, such as Lapis. Put {video-screenshot} in that field by itself.")
                    }
                    Text("The {book-cover} field also uses the paused frame for video cards.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Card audio") {
                    if ankiManager.hasAudioNote && noteType != AnkiManager.audioNote {
                        Button("Use Seiun Audio fields") { ankiManager.useAudioNote() }
                    }
                    if ankiManager.hasUnsupportedMobileAudioMapping || !ankiManager.needsAudio || !ankiManager.needsSasayakiAudio {
                        if ankiManager.useAnkiConnect {
                            Text("Add {audio} for pronunciation and {sasayaki-audio} for the spoken line to a field on your card back.")
                        } else {
                            Text("For both recordings, choose a note type with two extra fields on the card back. Put {audio} in one field and {sasayaki-audio} in the other. AnkiMobile needs each sound in its own field.")
                        }
                    } else {
                        Label("Word pronunciation", systemImage: "speaker.wave.2")
                        Label("Spoken line when available", systemImage: "waveform")
                    }
                    Text("Seiun uses a Japanese system voice when a pronunciation is missing. Spoken lines come from the selected video, podcast or audiobook.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    if ankiManager.shouldSuggestAnswer {
                        Text("The back of this card may be blank. To include a definition, put {glossary} in the answer field.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if !ankiManager.suggestedFields.isEmpty {
                        Button("Fill empty fields") { ankiManager.fillEmptyFields() }
                    }
                    ForEach(noteType.fields, id: \.self) { field in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(field)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if ankiManager.needsSeparatePictureField(field) {
                                Label("AnkiMobile skips the screenshot when this field contains other text.", systemImage: "exclamationmark.triangle")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                            
                            HStack {
                                TextField("None", text: Binding(
                                    get: { ankiManager.fieldMappings[field] ?? "" },
                                    set: { ankiManager.editField(field, value: $0) }
                                ))
                                .submitLabel(.done)
                                .onSubmit {
                                    ankiManager.save()
                                }
                                
                                Menu {
                                    Button("Clear mapping") {
                                        ankiManager.editField(field, value: "")
                                        ankiManager.save()
                                    }
                                    Divider()
                                    ForEach(availableHandlebars, id: \.self) { option in
                                        Button(option) {
                                            ankiManager.editField(field, value: option)
                                            ankiManager.save()
                                        }
                                    }
                                } label: {
                                    Image(systemName: "chevron.up.chevron.down")
                                }
                                .accessibilityLabel("Choose mapping for \(field)")
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                    
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Tags")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        
                        TextField("None", text: $ankiManager.tags)
                            .submitLabel(.done)
                            .onSubmit {
                                ankiManager.save()
                            }
                    }
                } header: {
                    Text("Fields")
                } footer: {
                    if ankiManager.selectedDeck != nil, !ankiManager.canAddNotes, let first = ankiManager.firstField {
                        Text("Set the first field (\(first)) to {expression} to enable the + button. Use {glossary} for the definition.")
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .seiunSettingsScreen()
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: ["colpkg", "apkg"].map { UTType(filenameExtension: $0)! }
        ) { result in
            if case .success(let url) = result {
                Task {
                    do {
                        try await ankiManager.importAnkiBackupAsync(from: url)
                    } catch {
                        ankiManager.errorMessage = error.localizedDescription
                    }
                }
            }
        }
        .navigationTitle("Anki")
        .onDisappear { ankiManager.save() }
        .alert("Fetch from Anki?", isPresented: $confirmFetch) {
            Button("OK") {
                if ankiManager.useAnkiConnect {
                    Task { await ankiManager.fetchAnkiConnect() }
                } else {
                    ankiManager.requestInfo()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Mappings are kept for fields that still exist in the selected model.")
        }
        .alert("Error", isPresented: .init(
            get: { ankiManager.errorMessage != nil },
            set: { if !$0 { ankiManager.errorMessage = nil } }
        )) {
            Button("OK") { ankiManager.errorMessage = nil }
        } message: {
            Text(ankiManager.errorMessage ?? "")
        }
    }
}
