//
//  VideoLibraryView.swift
//  Hoshi Reader
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import UniformTypeIdentifiers
import ViewerCore

/// The Video tab.
struct VideoTab: View {
    var body: some View {
        VideoLibraryView()
            .task {
                let library = VideoLibraryStore.shared
                await library.addWelcomeIfNeeded(BundledMedia.samples.video)
                await library.progressSync.refresh(library)
            }
    }
}

/// The reader's own videos: copies kept in the app, or links to files left where they are.
struct VideoLibraryView: View {
    var library: VideoLibraryStore = .shared
    var playback: VideoPlaybackController = .shared
    /// The dictionary each opened player looks words up in.
    var makeLookup: () -> PodcastTranscriptLookup = { PodcastTranscriptLookup() }
    @State private var unlabelled: [URL] = []
    @State private var showingBookSync = false
    @State private var syncSelection: LocalMovie?
    @State private var openShow: String?
    @State private var importing = false
    @State private var importFolder = false
    @State private var importStorage: VideoStorage = .copy
    @State private var selectedMovie: LocalMovie?
    @State private var removing: LocalMovie?
    @State private var search = ""

    /// A player cannot be put on screen over a picker, alert, or first-launch sheet; a finished import waits.
    private var canPresentPlayback: Bool { unlabelled.isEmpty && !showingBookSync && !importing && removing == nil && library.error == nil && !FirstLaunchSetup.shared.isBlockingPresentation }

    private var movies: [LocalMovie] {
        library.movies.filter {
            search.isEmpty || $0.title.localizedCaseInsensitiveContains(search)
                || $0.episodeInfo.show?.localizedCaseInsensitiveContains(search) == true
        }
            .sorted { lhs, rhs in
                let leftDate = library.state(for: lhs).position.date
                let rightDate = library.state(for: rhs).position.date
                if leftDate != rightDate { return leftDate > rightDate }
                return lhs.addedAt > rhs.addedAt
            }
    }

    var body: some View {
        NavigationStack {
            List {
                let folders = VideoShowGroup.group(movies).filter { $0.name != nil }
                let pending = library.videoTransfers.jobs
                if !pending.isEmpty {
                    Section("Transfers") {
                        ForEach(pending) { job in
                            HStack {
                                Text(job.title)
                                Spacer()
                                VideoTransferButton(library: library, job: job)
                            }
                        }
                    }
                }
                if !folders.isEmpty {
                    Section("Shows") {
                        ForEach(folders) { group in
                            Button { openShow = group.id } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.fill").font(.title2).foregroundStyle(.tint)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(group.name ?? "").font(.headline)
                                        Text(group.items.count == 1 ? "1 episode" : "\(group.items.count) episodes")
                                            .font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Open show \(group.name ?? "")")
                            .accessibilityIdentifier("video-local-show-\(group.id)")
                        }
                    }
                }
                ForEach(movies.filter { $0.episodeInfo.showKey == nil }) { movie in
                    localRow(movie)
                }
            }
            .navigationDestination(item: $openShow) { key in
                if let group = VideoShowGroup.group(library.movies).first(where: { $0.id == key }) {
                    List(group.items) { movie in localRow(movie) }
                        .navigationTitle(group.name ?? "")
                        .toolbar {
                            ToolbarItem(placement: .primaryAction) {
                                Button("Book Sync", systemImage: "icloud") { showingBookSync = true }
                                    .accessibilityIdentifier("video-book-sync")
                            }
                        }
                }
            }
            .onChange(of: library.movies.map(\.episodeInfo.showKey)) { _, keys in
                if let openShow, !keys.contains(openShow) { self.openShow = nil }
            }
            .overlay {
                if library.movies.isEmpty && library.videoTransfers.jobs.isEmpty {
                    ContentUnavailableView {
                        Label("No videos", systemImage: "play.rectangle")
                    } description: {
                        Text("Choose a video and Japanese subtitles (SRT, ASS, SSA or WebVTT). Tap a word to look it up. Include a matching .translated.srt for offline translations.")
                    } actions: {
                        Button("Add video & subtitles…") { beginImport() }
                            .buttonStyle(.borderedProminent).accessibilityIdentifier("video-add")
                        Button("Play from a drive…") { beginImport(storage: .external) }
                            .accessibilityIdentifier("video-add-external")
                    }
                } else if movies.isEmpty && library.videoTransfers.jobs.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
            .navigationTitle("Video")
            .searchable(text: $search, prompt: "Find a video")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Book Sync", systemImage: "icloud") { showingBookSync = true }
                        .accessibilityIdentifier("video-book-sync")
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Section("Copy into the app") {
                            Button("Add video & subtitles…", systemImage: "doc.badge.plus") { beginImport() }
                            Button("Add a folder…", systemImage: "folder.badge.plus") { beginImport(folder: true) }
                        }
                        Section("Leave on the drive") {
                            Button("Play from a drive…", systemImage: "externaldrive") { beginImport(storage: .external) }
                            Button("Add a drive folder…", systemImage: "externaldrive.badge.plus") { beginImport(folder: true, storage: .external) }
                        }
                    } label: { Label("Add", systemImage: "plus") }
                    .accessibilityIdentifier("video-add-menu")
                }
            }
        }
        .sheet(isPresented: $showingBookSync, onDismiss: {
            if let selection = syncSelection {
                syncSelection = nil
                selectedMovie = library.movies.first { $0.id == selection.id }
            }
        }) {
            VideoBookSyncView(library: library) { movie in
                syncSelection = movie
                showingBookSync = false
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: importFolder ? [.folder] : [.data, .movie, .plainText], allowsMultipleSelection: true) { result in
            switch result {
            // Start the video just opened; a folder of several episodes stays in the list.
            case .success(let urls):
                Diagnostics.record("picker.selection_returned", ["count": .count(urls.count), "folder": .flag(importFolder)])
                let tracks = urls.filter { SubtitleSelection.extensions.contains($0.pathExtension.lowercased()) }
                if urls.count == 3, urls.contains(where: VideoOpenedFile.isVideo), tracks.count == 2,
                   !tracks.contains(where: SubtitleSelection.isTranslationSidecar),
                   tracks.contains(where: { $0.pathExtension.lowercased() == "srt" }) {
                    unlabelled = urls
                } else {
                    startImport(urls)
                }
            case .failure(let error):
                Diagnostics.failure("picker.failed", error); library.error = error.localizedDescription
            }
        }
        .confirmationDialog("Which file is the translated SRT?",
                            isPresented: Binding(get: { !unlabelled.isEmpty }, set: { if !$0 { unlabelled = [] } }),
                            titleVisibility: .visible, presenting: unlabelled) { urls in
            ForEach(urls.filter { $0.pathExtension.lowercased() == "srt" }, id: \.self) { file in
                Button(file.lastPathComponent) { startImport(urls, translation: file) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The other subtitle file will be used for Japanese. Name the translation .translated.srt to skip this step next time.")
        }
        .onChange(of: library.requestedPlayback?.id, initial: true) { _, _ in presentRequestedPlayback() }
        .onChange(of: canPresentPlayback) { _, ready in if ready { presentRequestedPlayback() } }
        .videoPlayerPresentation(item: $selectedMovie) { movie in
            VideoPlayerView(movie: movie, library: library, playback: playback, lookup: makeLookup())
        }
        .overlay {
            if let status = library.importStatus {
                VStack(spacing: 16) { ProgressView(); Text(status).lineLimit(3) }
                    .padding(30).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .confirmationDialog(removing.map { "Remove “\($0.title)”?" } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { movie in
            Button(movie.isExternal ? "Remove from the list" : "Delete the copy in this app", role: .destructive) { library.remove(movie) }
        } message: { movie in
            Text(movie.isExternal
                 ? "The video stays on its drive. Your place in it is kept in case you add it again."
                 : "The copy this app made is deleted; the file you added it from is not touched. Your place in it is kept in case you add it again.")
        }
        .videoSubtitleOffer(library: library, active: selectedMovie == nil && library.requestedPlayback == nil && canPresentPlayback)
        .alert("Video", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
    }

    private func startImport(_ urls: [URL], translation: URL? = nil) {
        let storage = importStorage
        Task { await library.importURLs(urls, openForPlayback: true, storage: storage, translation: translation) }
    }

    private func beginImport(folder: Bool = false, storage: VideoStorage = .copy) {
        Diagnostics.record("picker.open_requested", ["folder": .flag(folder), "external": .flag(storage == .external)])
        importFolder = folder; importStorage = storage; importing = true
    }

    private func presentRequestedPlayback() {
        // A completed import can arrive under another picker or alert. Keep it until that closes,
        // instead of starting a player that UIKit cannot put on screen.
        guard let request = library.requestedPlayback, canPresentPlayback else { return }
        library.requestedPlayback = nil
        if selectedMovie?.id == request.movie.id, playback.movie?.id == request.movie.id {
            // Attaching subtitles to the video that is playing keeps its session and its pause.
            playback.refreshMovie(request.movie)
        }
        selectedMovie = request.movie
    }

    /// A list gives a `Label` a wide icon column; in a caption line the icon sits next to its text.
    private func note(_ text: String, systemImage: String) -> some View {
        HStack(spacing: 4) { Image(systemName: systemImage); Text(text) }.accessibilityElement(children: .combine)
    }

    private func localRow(_ movie: LocalMovie) -> some View {
        row(movie)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("Remove", systemImage: "trash", role: .destructive) { removing = movie }
            }
            .contextMenu {
                if movie.isExternal {
                    Button("Reconnect video…", systemImage: "externaldrive") { beginImport(storage: .external) }
                }
                Button("Remove…", systemImage: "trash", role: .destructive) { removing = movie }
            }
    }

    private func row(_ movie: LocalMovie) -> some View {
        let state = library.state(for: movie)
        return Button { selectedMovie = movie } label: {
            VStack(alignment: .leading, spacing: 6) {
                if let label = movie.episodeInfo.label {
                    Text(label).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                }
                Text(movie.title).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                HStack(spacing: 12) {
                    note(movie.subtitleFile == nil ? "No subtitles yet" : "Japanese subtitles", systemImage: "captions.bubble")
                    if movie.isExternal { note("On a drive", systemImage: "externaldrive") }
                    Spacer(minLength: 0)
                    Text(state.duration.value > 0
                         ? "\(TimeLabel.format(state.position.value)) / \(TimeLabel.format(state.duration.value))"
                         : TimeLabel.format(state.position.value))
                        .monospacedDigit()
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                ProgressView(value: min(1, state.position.value / max(1, state.duration.value)))
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 4)
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("video-row-\(movie.id)")
    }
}
