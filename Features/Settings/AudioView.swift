//
//  AudioView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import UniformTypeIdentifiers

struct AudioView: View {
    @Environment(UserConfig.self) var userConfig
    @State private var nameInput = ""
    @State private var urlInput = ""
    @State private var isImporting = false
    @State private var importedSize: String?
    @State private var isCopying = false
    @State private var importError: String?
    
    var body: some View {
        @Bindable var userConfig = userConfig
        List {
            Section("Sources") {
                ForEach($userConfig.audioSources) { $source in
                    Toggle(isOn: $source.isEnabled) {
                        VStack(alignment: .leading) {
                            Text(source.name)
                                .lineLimit(1)
                            if !source.isDefault && source.url != UserConfig.localAudioSource.url {
                                Text(source.url)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .deleteDisabled(source.isDefault || source.url == UserConfig.localAudioSource.url)
                }
                .onDelete { indexSet in
                    userConfig.audioSources.remove(atOffsets: indexSet)
                }
                .onMove { source, destination in
                    userConfig.audioSources.move(fromOffsets: source, toOffset: destination)
                }
            }
            
            Section {
                TextField("Name", text: $nameInput)
                HStack {
                    TextField("URL", text: $urlInput)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button {
                        let trimmedURL = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedName = nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedURL.isEmpty && !userConfig.audioSources.contains(where: { $0.url == trimmedURL }) {
                            userConfig.audioSources.append(AudioSource(name: trimmedName, url: trimmedURL))
                            nameInput = ""
                            urlInput = ""
                        }
                    } label: {
                        Image(systemName: "plus")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Add Source")
                    .disabled(urlInput.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty || nameInput.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty)
                    .buttonStyle(.borderless)
                }
            } header: {
                Text("Add Source")
            } footer: {
                Text("Seiun uses a Japanese system voice when no recording is available. Add a Yomitan source or import local audio to hear recorded pronunciations first.")
            }
            
            Section {
                Toggle("Auto-play on Lookup", isOn: $userConfig.audioEnableAutoplay)
                Picker("Background Audio", selection: $userConfig.audioPlaybackMode) {
                    Text("Interrupt").tag(AudioPlaybackMode.interrupt)
                    Text("Lower Volume").tag(AudioPlaybackMode.duck)
                    Text("Keep Volume").tag(AudioPlaybackMode.mix)
                }
            }
            
            Section {
                Toggle("Enable", isOn: $userConfig.enableLocalAudio)
                if userConfig.enableLocalAudio {
                    Button("Import") {
                        isImporting = true
                    }
                    if let importedSize {
                        Button("Delete imported audio (\(importedSize))", role: .destructive) {
                            deleteAudioDb()
                        }
                    }
                }
            } header: {
                Text("Local Audio")
            } footer: {
                Text("Import a local audio database for offline dictionary audio. The local audio source is automatically added when enabled.")
            }
        }
        .seiunSettingsScreen()
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [UTType(filenameExtension: "db")!]
        ) { result in
            importAudioDb(result: result)
        }
        .onAppear {
            calcAudioDbSize()
        }
        .disabled(isCopying)
        .overlay {
            if isCopying { LoadingOverlay("Importing...") }
        }
        .alert("Could not import the audio database", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
        .navigationTitle("Audio")
    }
    
    private let audioDbURL: URL = {
        let docs = (try? BookStorage.getAppDirectory()) ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent(LocalFileServer.localAudioPath)
    }()
    
    private func deleteAudioDb() {
        try? BookStorage.delete(at: audioDbURL)
        importedSize = nil
    }
    
    private func importAudioDb(result: Result<URL, Error>) {
        isCopying = true
        Task {
            do {
                try await Self.installAudioDb(from: result.get())
            } catch {
                importError = "The database already on this device was kept. \(error.localizedDescription)"
            }
            isCopying = false
            calcAudioDbSize()
        }
    }

    /// These databases can be several gigabytes, on a drive or a network share.
    @concurrent nonisolated private static func installAudioDb(from source: URL) async throws {
        var url = try BookStorage.copySecurityScopedFile(from: source, to: LocalFileServer.localAudioPath)
        try? url.excludeFromBackup()
    }
    
    private func calcAudioDbSize() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: audioDbURL.path(percentEncoded: false)),
              let size = attributes[.size] as? Int64 else {
            importedSize = nil
            return
        }
        importedSize = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}
