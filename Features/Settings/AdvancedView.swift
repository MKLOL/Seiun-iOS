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
                Text("Help improve Seiun by sharing a random install ID, device and app details, screen size, language, library counts and reading settings with dragos.games. No titles, reading text or account details. Reports start after 20 hours, about once a day. Activity expires after 90 days and the install record after 90 days of inactivity. Turn off anytime to stop and clear the local ID.")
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
