// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

extension VideoEpisode {
    var label: String? {
        switch (season, episode) {
        case (let s?, let e?): "S\(s) · Episode \(e)"
        case (_, let e?): "Episode \(e)"
        case (let s?, _): "Season \(s)"
        default: nil
        }
    }
}

struct VideoTransferButton: View {
    let library: VideoLibraryStore
    let job: VideoTransfers.Job
    private var waiting: Bool { library.videoTransfers.waiting.contains(job.id) }
    private var active: Bool { !waiting && library.videoTransfers.jobs.first?.id == job.id }
    private var progress: Double { active ? library.videoTransfers.fraction : 0 }

    var body: some View {
        if waiting {
            Menu {
                Button("Try again", systemImage: "arrow.clockwise") { library.videoTransfers.resume(library) }
                Button("Cancel download", systemImage: "xmark", role: .destructive) { library.videoTransfers.cancel(job, in: library) }
            } label: { circle("arrow.clockwise") }
            .buttonStyle(.borderless)
            .accessibilityLabel("Interrupted download of \(job.title)")
        } else {
            Button { library.videoTransfers.cancel(job, in: library) } label: { circle(active ? "stop.fill" : "clock") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel transfer of \(job.title)")
                .accessibilityValue(active ? progress.formatted(.percent.precision(.fractionLength(0))) : "Queued")
        }
    }

    private func circle(_ symbol: String) -> some View {
        ZStack {
            Circle().stroke(.secondary.opacity(0.25), lineWidth: 3)
            Circle().trim(from: 0, to: progress)
                .stroke(style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.12), value: progress)
            Image(systemName: symbol).font(.caption)
        }
        .frame(width: 26, height: 26)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
}

/// Opening the sheet fetches metadata only. A tap on the arrow queues the entire episode.
struct VideoBookSyncView: View {
    static func showCaption(_ shown: BookSyncVideo, installed: Bool, suggestion: BookSyncVideo?) -> String {
        let label = shown.episodeInfo.label ?? shown.title
        if installed { return "On device · \(label)" }
        return shown.id == suggestion?.id ? "Up next · \(label)" : label
    }

    let library: VideoLibraryStore
    let play: (LocalMovie) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var candidate: LocalMovie?
    @State private var path: [String] = []
    @State private var selected: [String: String] = [:]
    @State private var syncingPositions = false
    @State private var positionStatus: String?
    private var settings: HttpSyncSettingsStore { .shared }
    private var sync: VideoTransfers { library.videoTransfers }
    private var groups: [VideoShowGroup<BookSyncVideo>] { VideoShowGroup.group(sync.remote) }
    private var installed: Set<String> { Set(library.movies.map(\.id)).subtracting(sync.missing) }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    NavigationLink {
                        VideoPositionSettings(library: library)
                    } label: {
                        Label("iCloud playback positions", systemImage: "icloud")
                    }
                    .accessibilityIdentifier("video-icloud-positions-settings")
                }
                if !settings.isConfigured {
                    Section {
                        NavigationLink("Connect private library") { HttpSyncSettingsView() }
                    } footer: {
                        Text("Connect your Book Sync account to transfer a video, its Japanese subtitles and its translated SRT together.")
                    }
                } else {
                    if let config = library.progressSync.config,
                       !library.movies.isEmpty || library.progressJournal.pending[config.account]?.isEmpty == false {
                        Section {
                            Button("Sync playback positions now", systemImage: "arrow.triangle.2.circlepath") {
                                syncPositions()
                            }
                            .accessibilityIdentifier("video-sync-positions")
                            .disabled(syncingPositions || library.writesBlocked)
                        } footer: {
                            if library.writesBlocked {
                                Text("Playback positions can’t sync while the video library is read-only.")
                            } else if syncingPositions {
                                ProgressView("Syncing playback positions…")
                            } else if let positionStatus {
                                Text(positionStatus).accessibilityIdentifier("video-sync-positions-status")
                            }
                        }
                    }
                    if sync.refreshing && !sync.loaded { ProgressView("Checking Book Sync…") }
                    if let error = sync.listingError {
                        Section {
                            Text(error)
                            Button("Retry listing") { Task { await sync.refresh(library) } }
                        }
                    }
                    catalogue
                }
            }
            .seiunGroupedScreen()
            .navigationTitle("Book Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if settings.isConfigured {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            library.artwork.refresh()
                            Task { await sync.refresh(library) }
                        }
                        .disabled(sync.refreshing)
                    }
                }
            }
            .navigationDestination(for: String.self) { key in
                if let group = groups.first(where: { $0.id == key }) {
                    episodeList(group)
                }
            }
            .sheet(item: $candidate) { movie in
                VideoUploadForm(library: library, movie: movie)
            }
        }
        .task(id: settings.currentConfig().generation) {
            syncingPositions = false
            positionStatus = nil
            candidate = nil
            selected = [:]
            path = []
            sync.connect(library)
            if settings.isConfigured { await sync.refresh(library) }
        }
    }

    private func syncPositions() {
        guard !syncingPositions, !library.writesBlocked, let config = library.progressSync.config else { return }
        syncingPositions = true
        positionStatus = nil
        Task {
            let errors = await library.progressSync.reconcile(library, config: config)
            // A reconnect resets the controls. Never publish the previous account’s result.
            guard config == library.progressSync.config else { return }
            syncingPositions = false
            if let error = errors.first {
                positionStatus = error
            } else if library.progressJournal.pending[config.account]?.isEmpty == false {
                positionStatus = "Some playback positions are still waiting to sync."
            } else {
                positionStatus = "Playback positions synced at \(Date.now.formatted(date: .omitted, time: .shortened))."
            }
        }
    }

    @ViewBuilder private var catalogue: some View {
        let installed = installed
        let shows = groups.filter { $0.name != nil }
        let remoteIDs = Set(sync.remote.map(\.id))
        let local = library.movies.filter { installed.contains($0.id) && !remoteIDs.contains($0.id) }
        if !shows.isEmpty {
            Section("Shows") {
                VideoShowShelf {
                    ForEach(shows) { group in
                        let suggestion = sync.suggestion(in: group.items, installed: installed, library: library)
                        // Keep the tapped episode pinned so its button becomes Play after downloading.
                        let shown = group.items.first { $0.id == selected[group.id] } ?? suggestion
                        let caption = shown.map { Self.showCaption($0, installed: installed.contains($0.id), suggestion: suggestion) }
                            ?? (group.items.count == 1 ? "1 episode" : "\(group.items.count) episodes")
                        VideoShowTile(artwork: library.artwork, show: group.id, name: group.name ?? "",
                                      caption: caption, identifier: "video-cloud-show-\(group.id)",
                                      open: { path.append(group.id) }) {
                            if let shown { action(shown, pin: group.id) }
                        }
                    }
                }
            }
        }
        if let ungrouped = groups.first(where: { $0.name == nil }) {
            Section("Videos") {
                ForEach(ungrouped.items) { item in episodeRow(item) }
            }
        } else if sync.loaded && sync.remote.isEmpty {
            Text("No videos in Book Sync yet.").foregroundStyle(.secondary)
        }
        if !local.isEmpty {
            Section("Upload from this device") {
                ForEach(local) { movie in
                    VStack(alignment: .leading) {
                        if let job = sync.jobs.first(where: { $0.movieID == movie.id }) {
                            HStack {
                                Text(movie.title)
                                Spacer()
                                VideoTransferButton(library: library, job: job)
                            }
                        } else {
                            Button { candidate = movie } label: {
                                Label(movie.title, systemImage: "icloud.and.arrow.up")
                            }
                            .disabled(!sync.loaded)
                            .accessibilityLabel("Upload \(movie.title)")
                        }
                        failure(movie.id)
                    }
                }
            }
        }
    }

    private func episodeList(_ group: VideoShowGroup<BookSyncVideo>) -> some View {
        let suggestion = sync.suggestion(in: group.items, installed: installed, library: library)
        return ScrollViewReader { proxy in
            List(group.items) { item in
                episodeRow(item, upNext: item.id == suggestion?.id).id(item.id)
            }
            .seiunGroupedScreen()
            .navigationTitle(group.name ?? "")
            .onAppear {
                if let next = selected[group.id] ?? suggestion?.id { proxy.scrollTo(next, anchor: .center) }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    VideoShowArtworkMenu(artwork: library.artwork, show: group.id)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func episodeRow(_ item: BookSyncVideo, upNext: Bool = false) -> some View {
        let movie = localCopy(item)
        return HStack {
            VStack(alignment: .leading, spacing: 4) {
                if let label = item.episodeInfo.label {
                    Text(label).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                }
                Text(item.title).font(.headline)
                HStack {
                    if upNext { Text("Up next").foregroundStyle(.tint).bold() }
                    if movie != nil { Text("On device") }
                    else if sync.missing.contains(item.id) { Text("Restore missing video") }
                    Text(ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file))
                }
                .font(.caption).foregroundStyle(.secondary)
                failure(item.id)
            }
            Spacer(minLength: 4)
            if let movie, !sync.jobs.contains(where: { $0.movieID == item.id }) {
                Menu {
                    Button("Upload again…", systemImage: "icloud.and.arrow.up") { candidate = movie }
                } label: {
                    Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More options for \(movie.title)")
                .buttonStyle(.borderless)
            }
            action(item)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder private func failure(_ id: String) -> some View {
        if let text = sync.failures[id] {
            Text(text).font(.caption).foregroundStyle(.red)
        }
    }

    private func localCopy(_ item: BookSyncVideo) -> LocalMovie? {
        sync.missing.contains(item.id) ? nil : library.movies.first { $0.id == item.id }
    }

    @ViewBuilder private func action(_ item: BookSyncVideo, pin: String? = nil) -> some View {
        if let job = sync.jobs.first(where: { $0.movieID == item.id }) {
            VideoTransferButton(library: library, job: job)
        } else if let movie = localCopy(item) {
            Button { play(movie) } label: {
                Image(systemName: "play.circle.fill").font(.title).frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Play \(item.title)")
        } else {
            Button {
                if let pin { selected[pin] = item.id }
                sync.enqueue(.download(item), in: library)
            } label: {
                Image(systemName: sync.failures[item.id] == nil ? "arrow.down.circle" : "arrow.clockwise.circle")
                    .font(.title).frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Download \(item.title)")
        }
    }
}

private struct VideoPositionSettings: View {
    let library: VideoLibraryStore

    var body: some View {
        let sync = library.progressSync.iCloud
        List {
            Section {
                Toggle("Sync positions with iCloud", isOn: Binding(get: { sync.enabled }, set: { enabled in
                    if enabled { sync.enable(library) } else { sync.disable() }
                }))
                .disabled(library.writesBlocked && !sync.enabled)
                .accessibilityIdentifier("video-icloud-positions")
                if sync.enabled {
                    Button("Sync now") { sync.sync(library) }
                        .disabled(library.writesBlocked || sync.working)
                }
                if sync.working {
                    ProgressView("Syncing playback positions…")
                } else if !sync.message.isEmpty {
                    Text(sync.message).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Enable on each device using the same Apple Account. Connect both devices to the same Book Sync library or leave both disconnected. Your private iCloud stores a movie fingerprint, position, duration and edit time. Videos and subtitles stay on your device.")
            }
            Section {
                Text("Book Sync is optional. For a linked library, use the same library on both devices. The most recent position is shared between enabled services, even after rewinding. Disconnecting keeps those positions separate from other libraries.")
            }
        }
        .seiunGroupedScreen()
        .navigationTitle("Playback positions")
        .navigationBarTitleDisplayMode(.inline)
    }
}
