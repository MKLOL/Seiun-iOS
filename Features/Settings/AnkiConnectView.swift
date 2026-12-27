//
//  AnkiConnectView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import UniformTypeIdentifiers

struct AnkiConnectView: View {
    @State private var ankiManager = AnkiManager.shared
    
    var body: some View {
        List {
            if AnkiManager.runsOnMac {
                MacAnkiSetup(anki: ankiManager)
            }
            Section {
                Toggle("Use AnkiConnect", isOn: $ankiManager.useAnkiConnect)
                    .onChange(of: ankiManager.useAnkiConnect) { _, _ in ankiManager.save() }
            } footer: {
                Text("This will replace AnkiMobile callbacks with AnkiConnect requests.")
            }
            if ankiManager.useAnkiConnect {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        TextField("Address", text: Binding(
                            get: { ankiManager.ankiConnectConfig?.url ?? "" },
                            set: { ankiManager.ankiConnectConfig?.url = $0 }
                        ))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .onSubmit { ankiManager.save() }
                    }
                    Button(ankiManager.isConnecting ? "Connecting…" : "Connect and fetch decks") {
                        Task { await ankiManager.fetchAnkiConnect() }
                    }
                    .disabled(ankiManager.isConnecting)
                } header: {
                    Text("Connection")
                } footer: {
                    AnkiConnectionStatus(anki: ankiManager)
                }
            }
            
            if ankiManager.useAnkiConnect && ankiManager.isConnected {
                Section("Settings") {
                    Picker("Duplicate Scope", selection: Binding(
                        get: { ankiManager.ankiConnectConfig?.duplicateScope ?? .collection },
                        set: { value in
                            ankiManager.ankiConnectConfig?.duplicateScope = value
                            ankiManager.save()
                        }
                    )) {
                        Text("Collection").tag(DuplicateScope.collection)
                        Text("Deck").tag(DuplicateScope.deck)
                        Text("Deck Root").tag(DuplicateScope.deckroot)
                    }
                    
                    Toggle("Check All Models", isOn: Binding(
                        get: { ankiManager.ankiConnectConfig?.checkAllModels ?? false },
                        set: { value in
                            ankiManager.ankiConnectConfig?.checkAllModels = value
                            ankiManager.save()
                        }
                    ))
                    
                    Toggle("Force Sync on adding card", isOn: Binding(
                        get: { ankiManager.ankiConnectConfig?.forceSync ?? false },
                        set: { value in
                            ankiManager.ankiConnectConfig?.forceSync = value
                            ankiManager.save()
                        }
                    ))
                }
            }
        }
        .navigationTitle("AnkiConnect")
        .onDisappear { ankiManager.save() }
    }
}

/// This is the iPad binary offered on Apple silicon. A Mac desktop installation
/// receives cards through the running add-on, not the AnkiMobile URL scheme.
struct MacAnkiSetup: View {
    let anki: AnkiManager

    var body: some View {
        Section("Anki on this Mac") {
            Text("In Anki, open Tools → Add-ons → Get Add-ons and enter 2055492159. Restart Anki, select your profile and leave it open.")
            if anki.offersLocalSetup {
                Button("Connect to Anki on this Mac") {
                    Task { await anki.connectOnThisMac() }
                }
                .disabled(anki.isConnecting)
                .accessibilityIdentifier("anki-connect-this-mac")
                Text("Fetches decks and note types from AnkiConnect on this Mac. Choose a deck and note type before saving a word.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text("A custom address is saved. To use this Mac, enter \(AnkiManager.localAddress) in AnkiConnect settings.")
            }
        }
    }
}

struct AnkiConnectionStatus: View {
    let anki: AnkiManager

    var body: some View {
        if anki.isConnecting {
            Text("Connecting to Anki…")
        } else if let message = anki.connectionMessage {
            Text(verbatim: message).foregroundStyle(.red)
        } else {
            Text(anki.isConnected ? "AnkiConnect connected" : "AnkiConnect not connected")
        }
    }
}
