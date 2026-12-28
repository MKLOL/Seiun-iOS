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
    @Environment(\.scenePhase) private var scenePhase
    @State private var library: LocalPodcastLibrary
    @State private var transcriptions: LocalPodcastTranscriptions
    @State private var playback: PodcastPlayback
    @State private var choosingFiles = false
    @State private var importing = 0
    @State private var transcriptionOffer: [String] = []
    @State private var offeredAtImport = Set<String>()
    @State private var playbackOffer: LocalPodcastEpisode?
    @State private var importError: String?
    @State private var transcriptEpisode: LocalPodcastEpisode?
    @State private var renaming: LocalPodcastEpisode?
    @State private var newTitle = ""
    @State private var deleting: LocalPodcastEpisode?
    @State private var backups: LocalPodcastBackups
    @State private var removingBackup: RecordingBackupEntry?

    init() {
        #if DEBUG
        if HoshiAutomation.isDeviceAcceptance {
            // One newly imported sample, with a fresh ID. Never reuse a local recording,
            // a connected Book Sync account, or the reader's playback position.
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let sample = LocalPodcastLibrary(root: root)
            let cloud = ICloudRecordingBackup()
            _library = State(initialValue: sample)
            _transcriptions = State(initialValue: LocalPodcastTranscriptions(library: sample))
            _playback = State(initialValue: PodcastPlayback(store: sample))
            _backups = State(initialValue: LocalPodcastBackups(library: sample) { (cloud, .iCloud, "icloud") })
            return
        }
        #endif
        _library = State(initialValue: .shared)
        _transcriptions = State(initialValue: .shared)
        _playback = State(initialValue: .local)
        _backups = State(initialValue: .shared)
    }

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
                    Section {
                        HStack {
                            Text(importError).foregroundStyle(.red)
                            Spacer()
                            Button { self.importError = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Dismiss")
                        }
                    }
                }
                if importing > 0 {
                    Section { ProgressView(importing == 1 ? "Adding recording…" : "Adding \(importing) recordings…") }
                }
                ForEach(library.episodes) { episode in
                    Section { row(episode) }
                }
                let waiting = HoshiAutomation.isDeviceAcceptance ? [] : backups.remoteOnly
                if !waiting.isEmpty {
                    Section {
                        ForEach(waiting) { entry in backedUpRow(entry) }
                    } header: {
                        Text(backups.destination == .library ? "In your library" : "In iCloud")
                    } footer: {
                        Text("Backed up from another device. Download a recording to listen to it here.")
                    }
                }
                if let listError = backups.listError {
                    Section { Text(listError).font(.caption).foregroundStyle(.secondary) }
                }
                if !library.episodes.isEmpty, !transcriptions.isSupported {
                    Section { Text("Transcription needs iOS 26 or later. Recordings still play.").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .overlay {
                if library.episodes.isEmpty, importing == 0, backups.remoteOnly.isEmpty {
                    ContentUnavailableView {
                        Label("Add Japanese audio", systemImage: "waveform")
                    } description: {
                        Text(transcriptions.isSupported
                             ? "Choose Japanese audio from Files. You can generate a timed transcript on this device and tap words to look them up."
                             : "Choose a podcast episode or any Japanese recording from Files to listen here. Transcription needs iOS 26 or later.")
                    } actions: {
                        Button("Add audio") { choosingFiles = true }
                            .accessibilityIdentifier("local-podcast-add-empty")
                    }
                }
            }
            .navigationTitle(HoshiAutomation.isDeviceAcceptance ? "Seiun device test" : "Japanese Podcasts")
            .toolbar {
                if !HoshiAutomation.isDeviceAcceptance {
                    PodcastSourcePicker()
                    PodcastStatisticsToolbar()
                }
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
            .onChange(of: backups.scopeKey) { removingBackup = nil }
            .onChange(of: library.episodes.first { $0.id == playback.episode?.id }?.title) { _, title in
                if let title { playback.retitle(title) }
            }
            .task { await library.addWelcomeIfNeeded(BundledMedia.samples.audio) }
            .task(id: scenePhase == .active ? backups.scopeKey : nil) {
                if scenePhase == .active { await backups.refresh() }
            }
            .alert(transcriptionOffer.count == 1 ? "Transcribe this recording?" : "Transcribe \(transcriptionOffer.count) recordings?",
                   isPresented: Binding(get: { importing == 0 && playbackOffer == nil && !transcriptionOffer.isEmpty },
                                        set: { if !$0 { transcriptionOffer = [] } }), presenting: transcriptionOffer) { ids in
                Button("Transcribe") { transcriptions.startConfirmedRecordings(ids) }
                Button("Not now", role: .cancel) {}
            } message: { _ in transcriptionMessage }
            .alert("Transcribe this recording?",
                   isPresented: Binding(get: { playbackOffer != nil }, set: { if !$0 { playbackOffer = nil } }),
                   presenting: playbackOffer) { episode in
                Button("Transcribe") {
                    transcriptions.startConfirmedRecordings([episode.id])
                    playback.resumeOriginal(episode.episode)
                }
                Button("Not now", role: .cancel) { playback.resumeOriginal(episode.episode) }
            } message: { _ in transcriptionMessage }
            .refreshable { await backups.refresh() }
            .fullScreenCover(item: $transcriptEpisode) { episode in
                NavigationStack { PodcastTranscriptView(episode: episode.episode, store: library, playback: playback) }
            }
            .alert("Rename recording", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Title", text: $newTitle)
                Button("Save") { if let renaming { library.rename(renaming.id, to: newTitle) }; renaming = nil }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
            .alert("Delete this recording and its transcript?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
                Button("Delete", role: .destructive) { if let deleting { delete(deleting) }; deleting = nil }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: {
                // A second device can remove a backup even while this alert is open.
                Text("This removes the recording and transcript from this device. Make sure you have another copy if you want to keep them.")
            }
            .alert("Remove this backup?", isPresented: Binding(get: { removingBackup != nil }, set: { if !$0 { removingBackup = nil } })) {
                Button("Remove backup", role: .destructive) { if let removingBackup { backups.removeBackup(removingBackup.id) }; removingBackup = nil }
                Button("Cancel", role: .cancel) { removingBackup = nil }
            } message: {
                Text("This recording is not on this device. Removing its backup deletes it from \(backups.destination.name).")
            }
        }
    }

    private var transcriptionMessage: Text {
        Text("Generate timed Japanese text with Apple’s on-device speech recognition. The first use may download a language model. You can also transcribe later.")
    }

    private func play(_ episode: LocalPodcastEpisode) {
        // An import already asked once. Resume the current recording without interrupting it.
        let justImported = offeredAtImport.remove(episode.id) != nil
        if !justImported, playback.episode?.id != episode.id, transcriptions.isSupported,
           !transcriptions.isBusy(episode.id), !library.hasTranscript(episode.id) {
            playbackOffer = episode
        } else {
            playback.resumeOriginal(episode.episode)
        }
    }

    @ViewBuilder private func row(_ episode: LocalPodcastEpisode) -> some View {
        Text(episode.title).font(.headline)
        Text(StatisticsMath.duration(episode.durationSeconds)).font(.caption).foregroundStyle(.secondary)
        let hasTranscript = library.hasTranscript(episode.id)
        if hasTranscript {
            Button { transcriptEpisode = episode } label: { Label("Read along", systemImage: "text.alignleft") }
                .accessibilityIdentifier("local-podcast-read-along")
        }
        if !hasTranscript || transcriptions.states[episode.id] != nil {
            switch transcriptions.states[episode.id] {
            case .waiting:
                ProgressView("Waiting to transcribe…")
                Button("Cancel") { transcriptions.cancel(episode.id) }
            case .extractingAudio:
                ProgressView("Preparing audio…")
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
        Button { play(episode) } label: { Label("Play", systemImage: "play.circle.fill") }
            .accessibilityIdentifier("local-podcast-play")
        backupProgress(episode.id)
        Menu {
            Button { newTitle = episode.title; renaming = episode } label: { Label("Rename", systemImage: "pencil") }
            backupActions(episode.id)
            if hasTranscript, transcriptions.isSupported, transcriptions.states[episode.id] == nil {
                Button { transcriptions.start(episode.id) } label: { Label("Transcribe again", systemImage: "arrow.clockwise") }
            }
            BugReportMenuButton(area: .podcasts)
            Button(role: .destructive) { deleting = episode } label: { Label("Delete", systemImage: "trash") }
                .disabled(!backups.canDeleteLocal(episode.id))
        } label: {
            Label("More", systemImage: "ellipsis.circle")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("local-podcast-more")
    }

    /// What the backup of a recording on this device is doing, or how it stands.
    @ViewBuilder private func backupProgress(_ id: String) -> some View {
        let place = backups.destination.name
        switch backups.activity[id] {
        case .uploading(let fraction):
            ProgressView("Backing up to \(place) · \(Int(fraction * 100))%", value: fraction)
            Button("Cancel") { backups.cancel(id) }
        case .downloading:
            ProgressView("Fetching the backup’s copy…")
        case .removing:
            ProgressView("Removing backup…")
        case nil:
            if let error = backups.errors[id] {
                Text(error).font(.caption).foregroundStyle(.red)
            } else {
                switch backups.status(id) {
                case .backedUp:
                    Label("Backed up to \(place)", systemImage: "checkmark.icloud").font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("local-podcast-backed-up")
                case .differs:
                    Label("Differs from the backup in \(place)", systemImage: "exclamationmark.icloud").font(.caption).foregroundStyle(.secondary)
                case .notBackedUp:
                    EmptyView()
                }
            }
        }
    }

    @ViewBuilder private func backupActions(_ id: String) -> some View {
        if backups.activity[id] == nil {
            switch backups.status(id) {
            case .notBackedUp:
                Button { backups.upload(id) } label: { Label("Back up to \(backups.destination.name)", systemImage: "icloud.and.arrow.up") }
            case .differs:
                Button { backups.upload(id) } label: { Label("Update backup from this device", systemImage: "icloud.and.arrow.up") }
                if backups.backupHasOtherCopy(id) {
                    Button { backups.useBackup(id) } label: { Label("Use the backup’s title and transcript", systemImage: "icloud.and.arrow.down") }
                }
                Button { backups.removeBackup(id) } label: { Label("Remove backup", systemImage: "icloud.slash") }
            case .backedUp:
                Button { backups.removeBackup(id) } label: { Label("Remove backup", systemImage: "icloud.slash") }
            }
        }
    }

    /// A recording that is in the backup and not on this device.
    @ViewBuilder private func backedUpRow(_ entry: RecordingBackupEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(PodcastRules.display(entry.meta.title) ?? "Recording").font(.headline)
            Text([StatisticsMath.duration(entry.meta.durationSeconds),
                  ByteCountFormatter.string(fromByteCount: entry.audioBytes, countStyle: .file),
                  entry.transcriptHash == nil ? nil : "Transcript"].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }
        switch backups.activity[entry.id] {
        case .downloading(let fraction):
            ProgressView("Downloading · \(Int(fraction * 100))%", value: fraction)
            Button("Cancel") { backups.cancel(entry.id) }
        case .removing:
            ProgressView("Removing backup…")
        case .uploading, nil:
            if let error = backups.errors[entry.id] { Text(error).font(.caption).foregroundStyle(.red) }
            Button { backups.download(entry.id) } label: { Label("Download", systemImage: "icloud.and.arrow.down") }
                .accessibilityIdentifier("local-podcast-download")
            Button(role: .destructive) { removingBackup = entry } label: { Label("Remove backup", systemImage: "trash") }
        }
    }

    private func add(_ urls: [URL]) {
        importError = nil
        for url in urls {
            importing += 1
            Task {
                defer { importing -= 1 }
                do {
                    let episode = try await library.importAudio(from: url)
                    if transcriptions.isSupported, !library.hasTranscript(episode.id) {
                        transcriptionOffer.append(episode.id)
                        offeredAtImport.insert(episode.id)
                    }
                } catch {
                    let reason = (error as? LocalPodcastError ?? .storage).errorDescription ?? ""
                    importError = [importError, "“\(url.lastPathComponent)”: \(reason)"].compactMap { $0 }.joined(separator: "\n")
                }
            }
        }
    }

    private func delete(_ episode: LocalPodcastEpisode) {
        guard backups.canDeleteLocal(episode.id) else { return }
        offeredAtImport.remove(episode.id)
        transcriptionOffer.removeAll { $0 == episode.id }
        transcriptions.cancel(episode.id)
        backups.cancel(episode.id)
        if playback.episode?.id == episode.id { playback.stop() }
        if transcriptEpisode?.id == episode.id { transcriptEpisode = nil }
        library.delete(episode.id)
    }
}
