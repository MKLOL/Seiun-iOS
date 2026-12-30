//
//  AdvancedView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI

struct AdvancedView: View {
    @State private var anonymousStats = AnonymousStatsReporter.shared
    var body: some View {
        List {
            Section {
                NavigationLink {
                    AudioView()
                } label: {
                    SettingsLabel("Audio", systemImage: "speaker.wave.2")
                }
                
                NavigationLink {
                    StatisticsSettingsView()
                } label: {
                    SettingsLabel("Statistics", systemImage: "chart.xyaxis.line")
                }
                
                NavigationLink {
                    SasayakiSettingsView()
                } label: {
                    SettingsLabel("Sasayaki (Audiobooks)", systemImage: "waveform")
                }
            }
            
            Section {
                NavigationLink {
                    AnkiConnectView()
                } label: {
                    SettingsLabel("AnkiConnect", systemImage: "app.connected.to.app.below.fill")
                }
            }

            Section {
                Toggle("Share usage statistics", isOn: Binding(
                    get: { anonymousStats.enabled }, set: { anonymousStats.setEnabled($0) }
                ))
            } footer: {
                Text("A random install ID, app and iOS version, device model, screen size, language, library counts, reading settings and reader layout, about once a day. No book titles, reading text, account or sync token. The first report waits 20 hours; turning this off deletes the ID.")
            }
            
            Section {
                NavigationLink {
                    BackupView()
                } label: {
                    SettingsLabel("Backup", systemImage: "externaldrive")
                }

                NavigationLink {
                    StorageCleanupView()
                } label: {
                    SettingsLabel("Storage Cleanup", systemImage: "trash")
                }
            }
            
        }
        .seiunSettingsScreen()
        .navigationTitle("Advanced")
    }
}
