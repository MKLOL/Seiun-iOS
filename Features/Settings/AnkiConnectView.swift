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
    @State private var draftAddress = ""
    
    var body: some View {
        List {
            if AnkiManager.runsOnMac {
                MacAnkiSetup(anki: ankiManager)
            }
            Section {
                Toggle("Use AnkiConnect", isOn: $ankiManager.useAnkiConnect)
                    .onChange(of: ankiManager.useAnkiConnect) { _, _ in ankiManager.save() }
            } footer: {
                Text("AnkiConnect sends cards to your chosen server. It also sends words from dictionary popups to check for duplicates before you add a card. Use a server you trust.")
            }
            if ankiManager.useAnkiConnect {
                Section {
                    TextField("Address", text: $draftAddress)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .disabled(ankiManager.isConnecting)
                    Button(ankiManager.isConnecting ? "Connecting…" : "Connect and fetch decks") {
                        let address = draftAddress
                        Task { await ankiManager.fetchAnkiConnect(address: address) }
                    }
                    .disabled(ankiManager.isConnecting || draftAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("Connection")
                } footer: {
                    if draftAddress != (ankiManager.ankiConnectConfig?.url ?? ""), !ankiManager.isConnecting {
                        Text("Connect to verify and save this address. Leaving without connecting discards your edit.")
                    }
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
        .seiunSettingsScreen()
        .navigationTitle("AnkiConnect")
        .onChange(of: ankiManager.ankiConnectConfig?.url, initial: true) { _, address in
            draftAddress = address ?? ""
        }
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
                Text("Choose a deck and note type. Seiun sends cards and checks for duplicate words in the profile open in Anki on this Mac.")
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
