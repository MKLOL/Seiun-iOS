import SwiftUI
import UniformTypeIdentifiers

extension PodcastPlayback {
    /// Plays the reader's own recordings. The server library keeps its own player, and the
    /// two hand the audio session to each other like any other long-form audio in the app.
    static let local = PodcastPlayback(store: LocalPodcastLibrary.shared, speedKey: "localPodcastPlaybackSpeed")
}

/// The reader's own Japanese audio: add a file, have it transcribed on the device, then
/// listen while reading along and looking words up.
struct LocalPodcastsView: View {
    @State private var library = LocalPodcastLibrary.shared
    @State private var transcriptions = LocalPodcastTranscriptions.shared
    @State private var playback = PodcastPlayback.local
    @State private var choosingFiles = false
    @State private var importing = 0
    @State private var importError: String?
    @State private var transcriptEpisode: LocalPodcastEpisode?
    @State private var renaming: LocalPodcastEpisode?
    @State private var newTitle = ""
    @State private var deleting: LocalPodcastEpisode?

    var body: some View {
        NavigationStack {
            List {
                if let playing = playback.episode {
                    Section("Now playing") {
                        Text(PodcastRules.display(playing.title) ?? "Recording").font(.headline)
                        PodcastPlaybackControls(playback: playback)
                    }
                }
                if let error = playback.error {
                    Section { Text(error).foregroundStyle(.red) }
                }
                if let importError {
                    Section { Text(importError).foregroundStyle(.red) }
                }
                if importing > 0 {
                    Section { ProgressView(importing == 1 ? "Adding recording…" : "Adding \(importing) recordings…") }
                }
                ForEach(library.episodes) { episode in
                    Section { row(episode) }
                }
                if !library.episodes.isEmpty, !transcriptions.isSupported {
                    Section { Text("Transcription needs iOS 26 or later. Recordings still play.").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .overlay {
                if library.episodes.isEmpty, importing == 0 {
                    ContentUnavailableView {
                        Label("Add Japanese audio", systemImage: "waveform")
                    } description: {
                        Text(transcriptions.isSupported
                             ? "Choose a podcast episode or any Japanese recording from Files. It is transcribed on this device, so you can read along and tap words to look them up."
                             : "Choose a podcast episode or any Japanese recording from Files to listen here. Transcription needs iOS 26 or later.")
                    } actions: {
                        Button("Add audio") { choosingFiles = true }
                            .accessibilityIdentifier("local-podcast-add-empty")
                    }
                }
            }
            .navigationTitle("Japanese Podcasts")
            .toolbar {
                PodcastSourcePicker()
                ToolbarItem(placement: .primaryAction) {
                    Button { choosingFiles = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add audio")
                        .accessibilityIdentifier("local-podcast-add")
                }
            }
            .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): add(urls)
                case .failure: importError = LocalPodcastError.unreadable.errorDescription
                }
            }
            .fullScreenCover(item: $transcriptEpisode) { episode in
                NavigationStack { PodcastTranscriptView(episode: episode.episode, store: library, playback: playback) }
            }
            .alert("Rename recording", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Title", text: $newTitle)
                Button("Save") { if let renaming { library.rename(renaming.id, to: newTitle) }; renaming = nil }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
            .confirmationDialog("Delete this recording and its transcript?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) { if let deleting { delete(deleting) }; deleting = nil }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: {
                Text("The file you imported it from is not affected.")
            }
        }
    }

    @ViewBuilder private func row(_ episode: LocalPodcastEpisode) -> some View {
        Text(episode.title).font(.headline)
        Text(StatisticsMath.duration(episode.durationSeconds)).font(.caption).foregroundStyle(.secondary)
        if library.hasTranscript(episode.id) {
            Button { transcriptEpisode = episode } label: { Label("Read along", systemImage: "text.alignleft") }
                .accessibilityIdentifier("local-podcast-read-along")
        } else {
            switch transcriptions.states[episode.id] {
            case .waiting:
                ProgressView("Waiting to transcribe…")
                Button("Cancel") { transcriptions.cancel(episode.id) }
            case .preparingModel(let fraction):
                if let fraction { ProgressView("Downloading Apple’s Japanese speech model…", value: fraction) }
                else { ProgressView("Preparing Apple’s Japanese speech model…") }
                Button("Cancel") { transcriptions.cancel(episode.id) }
            case .transcribing(let fraction):
                ProgressView("Transcribing on this device · \(Int(fraction * 100))%", value: fraction)
                Button("Cancel") { transcriptions.cancel(episode.id) }
            case .failed(let message):
                Text(message).font(.caption).foregroundStyle(.red)
                Button { transcriptions.start(episode.id) } label: { Label("Try again", systemImage: "arrow.clockwise") }
            case nil:
                if transcriptions.isSupported {
                    Button { transcriptions.start(episode.id) } label: { Label("Transcribe", systemImage: "waveform.badge.magnifyingglass") }
                        .accessibilityIdentifier("local-podcast-transcribe")
                }
            }
        }
        Button { playback.resumeOriginal(episode.episode) } label: { Label("Play", systemImage: "play.circle.fill") }
            .accessibilityIdentifier("local-podcast-play")
        Menu {
            Button { newTitle = episode.title; renaming = episode } label: { Label("Rename", systemImage: "pencil") }
            if library.hasTranscript(episode.id), transcriptions.isSupported {
                Button { library.removeTranscript(episode.id); transcriptions.start(episode.id) } label: { Label("Transcribe again", systemImage: "arrow.clockwise") }
            }
            Button(role: .destructive) { deleting = episode } label: { Label("Delete", systemImage: "trash") }
        } label: { Label("More", systemImage: "ellipsis.circle") }
    }

    private func add(_ urls: [URL]) {
        importError = nil
        for url in urls {
            importing += 1
            Task {
                defer { importing -= 1 }
                do {
                    let episode = try await library.importAudio(from: url)
                    await transcriptions.startIfModelInstalled(episode.id)
                } catch {
                    importError = (error as? LocalPodcastError)?.errorDescription ?? LocalPodcastError.storage.errorDescription
                }
            }
        }
    }

    private func delete(_ episode: LocalPodcastEpisode) {
        transcriptions.cancel(episode.id)
        if playback.episode?.id == episode.id { playback.stop() }
        if transcriptEpisode?.id == episode.id { transcriptEpisode = nil }
        library.delete(episode.id)
    }
}
