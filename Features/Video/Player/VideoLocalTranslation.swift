// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftUI
import Translation
import ViewerCore

/// No session or system prompt until the user chooses a line or presses Prepare.
nonisolated enum VideoLocalTranslation {
    static let model = "Apple Translate"
    private static let prompt = "seiun-on-device-ja-en-v1"
    private static let batchSize = 16

    nonisolated struct Input: Sendable {
        let cue: SubtitleCue
        let text: String
    }

    nonisolated struct Reply: Sendable {
        let id: String?
        let text: String
    }

    nonisolated struct Summary: Sendable {
        let saved: Int
        let selected: String?
    }

    nonisolated enum Failure: LocalizedError {
        case changed, notWritable, noText, incomplete

        var errorDescription: String? {
            switch self {
            case .changed: "The subtitles changed. Reopen the video and try again."
            case .notWritable: "The library can’t save translations right now."
            case .noText: "There’s no text to translate in this subtitle."
            case .incomplete: "Apple Translate didn’t return all the requested lines. Try again to finish."
            }
        }
    }

    @concurrent static func inputs(for track: SubtitleTrack, cueID: String?,
                                   existing: [String: String]) async throws -> [Input] {
        var pending: [Input] = []
        for cue in track.cues {
            try Task.checkCancellation()
            guard cueID == nil || cue.id == cueID, existing[cue.id] == nil else { continue }
            let text = Furigana.stripInlineReadings(cue.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            pending.append(Input(cue: cue, text: text))
        }
        return pending
    }

    // Apple can return a batch out of order. Never pair a response by position
    // or persist a batch with a missing, duplicate or unknown identifier.
    static func entries(_ replies: [Reply], for batch: [Input], movieID: String,
                        fingerprint: String) throws -> [TranslationEntry] {
        guard replies.count == batch.count else { throw Failure.incomplete }
        var mapped: [String: String] = [:]
        for reply in replies {
            let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let id = reply.id, !text.isEmpty, mapped[id] == nil else { throw Failure.incomplete }
            mapped[id] = text
        }
        return try batch.map { input in
            guard let text = mapped.removeValue(forKey: input.cue.id) else { throw Failure.incomplete }
            return TranslationEntry(movieID: movieID, subtitleHash: fingerprint, cue: input.cue,
                                    translation: text, model: model, prompt: prompt)
        }
    }

    /// Capture the real track used by this library, not a title or a row index.
    /// An interrupted episode can resume by requesting just its remaining lines.
    @MainActor static func run(library: VideoLibraryStore, movie: LocalMovie, track: SubtitleTrack,
                               cueID: String?, active: () -> Bool = { true },
                               progress: (Int, Int) -> Void = { _, _ in },
                               savedBatch: (Int) -> Void = { _ in },
                               translate: ([Input]) async throws -> [Reply]) async throws -> Summary {
        try Task.checkCancellation()
        guard active() else { throw CancellationError() }
        guard let source = library.movies.first(where: { $0.id == movie.id }),
              source.addedAt == movie.addedAt, source.subtitleFile != nil,
              let current = try await library.loadTrack(for: source),
              current.fingerprint == track.fingerprint else { throw Failure.changed }
        if let cueID, !current.cues.contains(where: { $0.id == cueID }) { throw Failure.changed }

        func check() throws {
            try Task.checkCancellation()
            guard active() else { throw CancellationError() }
            guard let now = library.movies.first(where: { $0.id == source.id }),
                  now.addedAt == source.addedAt, now.subtitleFile == source.subtitleFile else { throw Failure.changed }
            guard !library.writesBlocked else { throw Failure.notWritable }
        }

        // Another window may have imported an SRT while the system was preparing
        // a language or translating. Recheck until the read spans one revision.
        var revision: Int?
        var known: [String: String] = [:]
        func refresh() async throws {
            try check()
            while revision != library.translationRevision {
                revision = library.translationRevision
                known = try await library.displayTranslations(for: source, track: current)
                try check()
            }
        }

        try await refresh()
        let pending = try await inputs(for: current, cueID: cueID, existing: known)
        try check()
        if let cueID, known[cueID] == nil && pending.isEmpty { throw Failure.noText }
        var saved = 0
        progress(0, pending.count)
        for lower in stride(from: 0, to: pending.count, by: batchSize) {
            try await refresh()
            let upper = min(lower + batchSize, pending.count)
            let batch = pending[lower..<upper].filter { known[$0.cue.id] == nil }
            if !batch.isEmpty {
                let replies = try await translate(batch)
                try check()
                let results = try entries(replies, for: batch, movieID: source.id, fingerprint: current.fingerprint)
                try await refresh()
                let new = results.filter { known[$0.cueID] == nil && library.translations[$0.id] == nil }
                if !new.isEmpty {
                    let before = library.translationRevision
                    let inserted = try await library.saveLocalTranslations(new, for: source, track: current)
                    if !inserted.isEmpty { savedBatch(inserted.count) }
                    try check()
                    saved += inserted.count
                    if inserted.count == new.count && library.translationRevision == before &+ 1 {
                        revision = library.translationRevision
                        for entry in inserted { known[entry.cueID] = entry.translation }
                    } else {
                        revision = nil
                        try await refresh()
                    }
                }
            }
            progress(upper, pending.count)
        }
        try check()
        return Summary(saved: saved, selected: cueID.flatMap { known[$0] })
    }
}

struct VideoPrepareTranslations: View {
    let library: VideoLibraryStore
    let movie: LocalMovie
    let track: SubtitleTrack
    let playback: VideoPlaybackController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VideoTranslationAction(library: library, movie: movie, track: track, cue: nil, playback: playback) { _ in }
                } header: {
                    Text(verbatim: movie.title)
                } footer: {
                    Text("Apple Translate works on this device. Only missing Japanese lines are translated into English. You may need to download the languages first. Keep this sheet open until it finishes. Closing it keeps completed batches.")
                }
                Section {
                    VideoSubtitleTemplateButton(track: track)
                } footer: {
                    Text("To prepare translations elsewhere, keep the cue numbers and timestamps, then import the translated SRT in Subtitle Settings.")
                }
            }
            .seiunSettingsScreen()
            .navigationTitle("Prepare translations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

#if SEIUN_MAC_BUILD
extension EnvironmentValues {
    @Entry var translatingLiveSubtitle = false
}
#endif

struct VideoTranslateLineButton: View {
    let library: VideoLibraryStore
    let movie: LocalMovie
    let track: SubtitleTrack
    let cue: SubtitleCue
    let playback: VideoPlaybackController
    let onTranslated: (String) -> Void

    var body: some View {
        VideoTranslationAction(library: library, movie: movie, track: track, cue: cue,
                               playback: playback, onTranslated: onTranslated)
            .id(movie.id + ":" + track.fingerprint + ":" + cue.id)
    }
}

private struct VideoTranslationAction: View {
    let library: VideoLibraryStore
    let movie: LocalMovie
    let track: SubtitleTrack
    let cue: SubtitleCue?
    let playback: VideoPlaybackController
    let onTranslated: (String) -> Void
    #if SEIUN_MAC_BUILD
    @Environment(\.translatingLiveSubtitle) private var translatingLiveSubtitle
    #endif
    @State private var request: UUID?
    @State private var completed = 0
    @State private var total = 0
    @State private var message: String?

    private static let languages = TranslationSession.Configuration(
        source: Locale.Language(identifier: "ja"), target: Locale.Language(identifier: "en"))

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let token = request {
                VStack(alignment: .leading, spacing: 8) {
                    if total > 0 && cue == nil {
                        ProgressView(value: Double(completed), total: Double(total)) {
                            Text("Prepared \(completed) of \(total)").monospacedDigit()
                        }
                    } else {
                        ProgressView("Translating…")
                    }
                    Button("Cancel", role: .cancel) {
                        cancel()
                        if completed > 0 { message = "Stopped. Completed translations were saved." }
                    }
                }
                .translationTask(Self.languages) { session in
                    await translate(using: session, token: token)
                }
                .id(token)
            } else {
                Button {
                    #if SEIUN_MAC_BUILD
                    // Keyboard and accessibility activation must pause on the
                    // chosen line too. Moving to the next cue cancels this task.
                    if translatingLiveSubtitle { playback.pauseForStudy() }
                    #endif
                    message = nil
                    completed = 0
                    total = 0
                    playback.recordVideoEvent(.translationRequest, cue: cue, source: cue == nil ? "batch" : "line")
                    request = UUID()
                } label: {
                    #if SEIUN_MAC_BUILD
                    let single = translatingLiveSubtitle ? "Pause & translate on device" : "Translate on device"
                    #else
                    let single = "Translate on device"
                    #endif
                    Label(cue == nil ? "Translate missing lines on device" : single, systemImage: "character.bubble")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier(cue == nil ? "video-prepare-missing" : "video-translate-line")
            }
            if let message {
                Text(verbatim: message).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { cancel() }
    }

    private func cancel() {
        guard request != nil else { return }
        recordResult("cancelled")
        request = nil
    }

    private func recordResult(_ source: String, saved: Int? = nil) {
        guard playback.movie?.id == movie.id, playback.track?.fingerprint == track.fingerprint else { return }
        playback.recordVideoEvent(.translationResult, cue: cue, source: source, value: saved.map { Double($0) })
    }

    private func translate(using session: TranslationSession, token: UUID) async {
        guard request == token else { return }
        defer { if request == token { request = nil } }
        do {
            let result = try await VideoLocalTranslation.run(
                library: library, movie: movie, track: track, cueID: cue?.id,
                active: { request == token },
                progress: { completed = $0; total = $1 },
                savedBatch: { count in
                    guard playback.movie?.id == movie.id, playback.track?.fingerprint == track.fingerprint else { return }
                    playback.recordVideoEvent(.translationSaved, cue: cue, source: cue == nil ? "batch" : "line",
                                              value: Double(count))
                }
            ) { batch in
                let requests = batch.map {
                    TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.cue.id)
                }
                // Build the stream synchronously on this task. Only the Sendable
                // responses cross suspension points, one batch at a time.
                var replies: [VideoLocalTranslation.Reply] = []
                for try await response in session.translate(batch: requests) {
                    try Task.checkCancellation()
                    replies.append(.init(id: response.clientIdentifier, text: response.targetText))
                }
                return replies
            }
            guard request == token else { return }
            guard !Task.isCancelled else { cancel(); return }
            recordResult(cue == nil ? "batch" : "line", saved: result.saved)
            if let text = result.selected {
                onTranslated(text)
            } else if result.saved == 0 {
                message = "No lines left to translate."
            } else {
                message = result.saved == 1 ? "Saved one translation." : "Saved \(result.saved) translations."
            }
        } catch {
            guard request == token else { return }
            guard !Task.isCancelled, !(error is CancellationError) else { cancel(); return }
            recordResult("failed")
            message = error.localizedDescription
        }
    }
}
