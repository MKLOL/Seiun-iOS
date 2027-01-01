//
//  DiagnosticsView.swift
//  Hoshi Reader
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
#if SEIUN_MAC_BUILD
import CoreTransferable
import UniformTypeIdentifiers
import enum ViewerCore.Diagnostics

/// The full playback log is read only for its own share action. Keep it separate from
/// crash reports and avoid leaving an additional copy in the temporary directory.
private nonisolated struct PlaybackLogExport: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { (_: Self) in
            try await Diagnostics.report()
        }
        .suggestedFileName("Seiun-Playback.txt")
    }
}

#endif

struct DiagnosticsView: View {
    @State private var sections: [String]?
    @State private var file: URL?
    #if SEIUN_MAC_BUILD
    @State private var playbackStatus = ""
    #endif

    var body: some View {
        Group {
            if let sections {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        #if SEIUN_MAC_BUILD
                        VStack(alignment: .leading, spacing: 6) {
                            ShareLink(item: PlaybackLogExport(), preview: SharePreview("Seiun playback log")) {
                                Label("Share Playback Log", systemImage: "film")
                            }
                            Text("Includes playback times, seeks and audio and video counters. Excludes titles, filenames and subtitle text.")
                            Text(playbackStatus).foregroundStyle(.secondary)
                        }
                        .font(.footnote)
                        Divider()
                        Text("Crash and exit reports").font(.headline)
                        #endif
                        ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                            Text(section)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding()
                }
                .accessibilityIdentifier("diagnostics-report")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .seiunScreen()
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let file {
                ShareLink(item: file) { Label("Share Diagnostics", systemImage: "square.and.arrow.up") }
            }
        }
        .task {
            #if SEIUN_MAC_BUILD
            playbackStatus = await Diagnostics.status()
            #endif
            let report = await DiagnosticsReport.current()
            sections = report.sections
            // The share sheet saves or sends a file, so the report keeps its name and line breaks.
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(DiagnosticsReport.fileName())
            if (try? Data(report.text.utf8).write(to: url, options: .atomic)) != nil { file = url }
        }
    }
}
