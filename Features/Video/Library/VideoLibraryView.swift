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
            .task(id: HttpSyncSettingsStore.shared.currentConfig().generation) {
                let library = VideoLibraryStore.shared
                await library.artwork.loadPublished(for: Set(library.movies.compactMap(\.episodeInfo.showKey)))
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
    @State private var showingHistory = false
    @State private var showingStatistics = false
    #if SEIUN_MAC_BUILD
    @Environment(UserConfig.self) private var config
    @State private var showingSaved = false
    #endif
    @State private var syncSelection: LocalMovie?
    @State private var openShow: String?
    @State private var importing = false
    @State private var importFolder = false
    @State private var importStorage: VideoStorage = .copy
    @State private var selectedMovie: LocalMovie?
    @State private var removing: LocalMovie?
    @State private var search = ""

    /// A player cannot be put on screen over a picker, alert, or first-launch sheet; a finished import waits.
    private var canPresentPlayback: Bool {
        #if SEIUN_MAC_BUILD
        if showingSaved { return false }
        #endif
        return unlabelled.isEmpty && !showingBookSync && !showingHistory && !showingStatistics && !importing && removing == nil && library.error == nil && !FirstLaunchSetup.shared.isBlockingPresentation
    }

    /// Keep shows on the shelf when browsing. A search result opens the matching episode
    /// directly instead of opening its entire show and losing the filter.
    static func results(_ movies: [LocalMovie], matching query: String) -> [LocalMovie] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return movies.filter { movie in
            let info = movie.episodeInfo
            if term.isEmpty { return info.showKey == nil }
            return movie.title.localizedCaseInsensitiveContains(term)
                || info.show?.localizedCaseInsensitiveContains(term) == true
                || info.label?.localizedCaseInsensitiveContains(term) == true
        }
    }

    /// Prefer the last episode actually watched, even after an intentional rewind.
    /// The player restarts finished videos, so never offer one as a resume target.
    static func resumeEpisode(in episodes: [LocalMovie], missing: Set<String>,
                              state: (LocalMovie) -> MovieState) -> (movie: LocalMovie, time: Double)? {
        var latest: (movie: LocalMovie, time: Double)?
        var stamp = Date.distantPast
        for movie in episodes where !missing.contains(movie.id) {
            let saved = state(movie)
            let time = VideoProgress.resumeTime(saved)
            guard time > 0, saved.position.date >= stamp else { continue }
            latest = (movie, time)
            stamp = saved.position.date
        }
        return latest
    }

    private func showTile(_ group: VideoShowGroup<LocalMovie>) -> some View {
        let resume = Self.resumeEpisode(in: group.items, missing: library.videoTransfers.missing,
                                        state: library.state(for:))
        let count = group.items.count == 1 ? "1 episode" : "\(group.items.count) episodes"
        let caption = resume.map { "Continue · \($0.movie.episodeInfo.label ?? TimeLabel.format($0.time))" } ?? count
        return VideoShowTile(artwork: library.artwork, show: group.id, name: group.name ?? "",
                             caption: caption, identifier: "video-local-show-\(group.id)", remote: false,
                             open: { openShow = group.id }) {
            if let resume {
                Button { selectedMovie = resume.movie } label: {
                    Image(systemName: "play.circle.fill").font(.title).frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Continue watching \(resume.movie.title)")
                .accessibilityValue(TimeLabel.format(resume.time))
                .accessibilityIdentifier("video-continue-\(group.id)")
            }
        }
    }

    var body: some View {
        #if SEIUN_MAC_BUILD
        let studyConfig = config
        #endif
        let browsing = search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let rows = Self.results(library.movies, matching: search).sorted { lhs, rhs in
            let leftDate = library.state(for: lhs).position.date
            let rightDate = library.state(for: rhs).position.date
            if leftDate != rightDate { return leftDate > rightDate }
            return lhs.addedAt > rhs.addedAt
        }
        NavigationStack {
            List {
                let folders = browsing ? VideoShowGroup.group(library.movies).filter { $0.name != nil } : []
                let pending = library.videoTransfers.jobs
                if !pending.isEmpty {
                    Section("Transfers") {
                        ForEach(pending) { job in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(job.title)
                                    if library.videoTransfers.waiting.contains(job.id), let text = library.videoTransfers.failures[job.movieID] {
                                        Text(text).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                VideoTransferButton(library: library, job: job)
                            }
                        }
                    }
                }
                if !folders.isEmpty {
                    Section("Shows") {
                        VideoShowShelf {
                            ForEach(folders) { group in showTile(group) }
                        }
                    }
                }
                ForEach(rows) { movie in
                    localRow(movie)
                }
            }
            .seiunGroupedScreen()
            .navigationDestination(item: $openShow) { key in
                if let group = VideoShowGroup.group(library.movies).first(where: { $0.id == key }) {
                    List(group.items) { movie in localRow(movie) }
                        .seiunGroupedScreen()
                        .navigationTitle(group.name ?? "")
                        .toolbar {
                            ToolbarItem(placement: .primaryAction) {
                                VideoShowArtworkMenu(artwork: library.artwork, show: group.id, remote: false)
                            }
                            ToolbarItem(placement: .primaryAction) {
                                Button("Book Sync", systemImage: "icloud") { showingBookSync = true }
                                    .labelStyle(.iconOnly)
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
                            .seiunProminentButton()
                            .accessibilityIdentifier("video-add")
                        Button("Play from a drive…") { beginImport(storage: .external) }
                            .tint(Color.seiunAccent)
                            .accessibilityIdentifier("video-add-external")
                    }
                } else if !browsing && rows.isEmpty && library.videoTransfers.jobs.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
            .navigationTitle("Video")
            .searchable(text: $search, prompt: "Find a video")
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    #if SEIUN_MAC_BUILD
                    StudySavedButton(marks: library.studyMarks, presented: $showingSaved, fromLibrary: true)
                    #endif
                    Button("Translation history", systemImage: "clock.arrow.circlepath") { showingHistory = true }
                        .accessibilityIdentifier("video-library-history")
                    Button("Video statistics", systemImage: "chart.bar") { showingStatistics = true }
                        .accessibilityIdentifier("video-library-statistics")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Book Sync", systemImage: "icloud") { showingBookSync = true }
                        .labelStyle(.iconOnly)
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
                    } label: { Label("Add", systemImage: "plus").labelStyle(.iconOnly) }
                    .seiunAddButton()
                    .accessibilityIdentifier("video-add-menu")
                }
            }
        }
        #if SEIUN_MAC_BUILD
        .sheet(isPresented: $showingSaved) {
            SavedStudyView(library: library, playback: playback, config: studyConfig)
        }
        #endif
        .sheet(isPresented: $showingHistory) {
            VideoTranslationHistory(library: library)
        }
        .sheet(isPresented: $showingStatistics) {
            VideoStudyView(playback: playback, library: library)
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
                if VideoOpenedFile.needsTranslationChoice(urls) {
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
        let state = library.state(for: movie)
        return row(movie, state: state)
            .disabled(library.updatingWatched.contains(movie.id))
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                watchedAction(movie, watched: state.isWatched)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                // SwiftUI optimistically hides rows with destructive swipe actions.
                // Only the confirmation dialog can commit the removal.
                Button(movie.isExternal ? "Remove" : "Delete", systemImage: "trash") { removing = movie }
                    .tint(.red)
                watchedAction(movie, watched: state.isWatched)
            }
            .contextMenu {
                watchedAction(movie, watched: state.isWatched)
                if movie.isExternal {
                    Button("Reconnect video…", systemImage: "externaldrive") { beginImport(storage: .external) }
                }
                Button("Remove…", systemImage: "trash", role: .destructive) { removing = movie }
            }
    }

    private func watchedAction(_ movie: LocalMovie, watched: Bool) -> some View {
        Button(watched ? "Mark as unwatched" : "Mark as watched",
               systemImage: watched ? "arrow.counterclockwise" : "checkmark.circle") {
            Task { await library.setWatched(!watched, for: movie) }
        }
        .tint(watched ? .indigo : .green)
        .disabled(library.writesBlocked || library.updatingWatched.contains(movie.id))
    }

    private func row(_ movie: LocalMovie, state: MovieState) -> some View {
        return Button { selectedMovie = movie } label: {
            VStack(alignment: .leading, spacing: 6) {
                let info = movie.episodeInfo
                if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let show = info.show, !show.isEmpty {
                    Text(show).font(.subheadline).lineLimit(1)
                }
                if let label = info.label {
                    Text(label).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Text(movie.title).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                    if library.updatingWatched.contains(movie.id) {
                        ProgressView().controlSize(.small)
                    } else if state.isWatched {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            .accessibilityLabel("Watched")
                    }
                }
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
