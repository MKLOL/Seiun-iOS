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
    @State private var importing = false
    @State private var attachTo: LocalPodcastEpisode?
    @State private var attachingID: String?
    @State private var replacement: (file: LocalTranscriptImport, hash: String)?
    @State private var retranscribe: LocalPodcastEpisode?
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
    @State private var restoringBackup: RecordingBackupEntry?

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
            backupControls
            .onChange(of: backups.scopeKey) { removingBackup = nil; restoringBackup = nil }
            .onChange(of: library.episodes.first { $0.id == playback.episode?.id }?.title) { _, title in
                if let title { playback.retitle(title) }
            }
            .task { await library.addWelcomeIfNeeded(BundledMedia.samples.audio) }
            .task(id: scenePhase == .active ? backups.scopeKey : nil) {
                if scenePhase == .active { await backups.refresh() }
            }
            .alert(transcriptionOffer.count == 1 ? "Transcribe this recording?" : "Transcribe \(transcriptionOffer.count) recordings?",
                   isPresented: Binding(get: { !importing && importError == nil && playbackOffer == nil && !transcriptionOffer.isEmpty },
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
            .alert("Generate a new transcript?", isPresented: Binding(get: { retranscribe != nil },
                   set: { if !$0 { retranscribe = nil } }), presenting: retranscribe) { episode in
                Button("Transcribe again", role: .destructive) { transcriptions.start(episode.id) }
                Button("Cancel", role: .cancel) {}
            } message: { episode in
                Text("When finished, this replaces the transcript for “\(episode.title)”, including any imported translations and readings.")
            }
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
        }
    }

    private var backupControls: some View {
        importControls
            .alert("Use this backup?", isPresented: Binding(get: { restoringBackup != nil },
                   set: { if !$0 { restoringBackup = nil } }), presenting: restoringBackup) { entry in
                Button("Use backup", role: .destructive) {
                    if backups.remote[entry.id] == entry { backups.useBackup(entry.id) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { entry in
                if entry.transcriptHash == nil {
                    Text("This replaces the recording’s title on this device. Your transcript will stay as it is.")
                } else {
                    Text("This replaces the title and transcript on this device, including any imported translations and readings.")
                }
            }
            .alert("Remove this backup?", isPresented: Binding(get: { removingBackup != nil },
                   set: { if !$0 { removingBackup = nil } }), presenting: removingBackup) { entry in
                Button("Remove backup", role: .destructive) {
                    if backups.remote[entry.id] == entry { backups.removeBackup(entry.id) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { entry in
                if library.backupMeta(entry.id) != nil {
                    Text("This deletes the backup from \(backups.destination.name). Your recording and transcript stay on this device.")
                } else {
                    Text("This recording is not on this device. Removing its backup deletes it from \(backups.destination.name).")
                }
            }
    }

    private var recordingList: some View {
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
            if importing {
                Section { ProgressView("Importing…") }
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
            if !library.episodes.isEmpty {
                Section {} footer: {
                    Text("Select audio and an SRT, VTT, or Book Sync JSON transcript together in Files. Match filenames for multiple recordings. For Book Sync, use the original audio.")
                    if !transcriptions.isSupported {
                        Text("Generating a transcript requires a supported device with iOS 26 or later.")
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .seiunBackground(grouped: true)
        .overlay {
            if library.episodes.isEmpty, !importing, backups.remoteOnly.isEmpty {
                ContentUnavailableView {
                    Label("Add Japanese audio", systemImage: "waveform")
                } description: {
                    Text("Choose Japanese audio from Files. You can select an SRT, VTT, or Book Sync JSON transcript with it to read along and look up words.")
                } actions: {
                    Button("Add audio") { choosingFiles = true }
                        .accessibilityIdentifier("local-podcast-add-empty")
                }
            }
        }
        .navigationTitle(HoshiAutomation.isDeviceAcceptance ? "Seiun device test" : "Japanese Podcasts")
        .tint(Color.seiunAccent)
        .toolbar {
            if !HoshiAutomation.isDeviceAcceptance {
                PodcastSourcePicker()
                PodcastStatisticsToolbar()
            }
            ToolbarItem(placement: .primaryAction) {
                Button { choosingFiles = true } label: { Image(systemName: "plus") }
                    .seiunAddButton()
                    .accessibilityLabel("Add audio")
                    .accessibilityHint("Select audio with an optional transcript")
                    .accessibilityIdentifier("local-podcast-add")
                    .disabled(importing)
            }
        }
    }

    private var importControls: some View {
        recordingList
            .fileImporter(isPresented: $choosingFiles,
                          allowedContentTypes: (attachTo == nil ? [UTType.audio] : []) + LocalPodcastImport.transcriptTypes,
                          allowsMultipleSelection: attachTo == nil) { result in
                defer { attachTo = nil }
                switch result {
                case .success(let urls): add(urls, to: attachTo)
                case .failure: importError = LocalPodcastError.unreadable.errorDescription
                }
            } onCancellation: { attachTo = nil }
            .alert("Couldn’t import files", isPresented: Binding(get: { importError != nil },
                   set: { if !$0 { importError = nil } }), presenting: importError) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text(verbatim: $0) }
            .alert("Replace this transcript?", isPresented: Binding(get: { replacement != nil },
                   set: { if !$0 { replacement = nil } }), presenting: replacement) { item in
                Button("Replace", role: .destructive) {
                    do { try install(item.file, replacing: item.hash) }
                    catch { importError = error.localizedDescription }
                }
                Button("Cancel", role: .cancel) {}
            } message: { item in
                Text("This replaces the saved transcript for “\(item.file.episode.title)” on this device. Your audio and listening position stay the same.")
            }
    }

    private var transcriptionMessage: Text {
        Text("Generate timed Japanese text with Apple’s on-device speech recognition. The first use may download a language model. You can also transcribe later.")
    }

    private func play(_ episode: LocalPodcastEpisode) {
        // An import already asked once. Resume the current recording without interrupting it.
        let justImported = offeredAtImport.remove(episode.id) != nil
        if !importing, !justImported, playback.episode?.id != episode.id, transcriptions.isSupported,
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
        } else {
            importTranscriptButton(episode, replace: false)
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
                Button {
                    if hasTranscript { retranscribe = episode } else { transcriptions.start(episode.id) }
                } label: { Label("Try again", systemImage: "arrow.clockwise") }
            case nil:
                if transcriptions.isSupported {
                    Button { transcriptions.start(episode.id) } label: { Label("Transcribe", systemImage: "waveform.badge.magnifyingglass") }
                        .accessibilityIdentifier("local-podcast-transcribe")
                        .disabled(attachingID == episode.id)
                }
            }
        }
        Button { play(episode) } label: { Label("Play", systemImage: "play.circle.fill") }
            .accessibilityIdentifier("local-podcast-play")
        backupProgress(episode.id)
        Menu {
            Button { newTitle = episode.title; renaming = episode } label: { Label("Rename", systemImage: "pencil") }
            if hasTranscript { importTranscriptButton(episode, replace: true) }
            backupActions(episode.id)
            if hasTranscript, transcriptions.isSupported, transcriptions.states[episode.id] == nil {
                Button { retranscribe = episode } label: { Label("Transcribe again", systemImage: "arrow.clockwise") }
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
        .disabled(attachingID == episode.id)
    }

    private func importTranscriptButton(_ episode: LocalPodcastEpisode, replace: Bool) -> some View {
        Button {
            attachTo = episode
            choosingFiles = true
        } label: {
            Label(replace ? "Replace transcript…" : "Import transcript", systemImage: "doc.badge.plus")
        }
        .accessibilityIdentifier("local-podcast-import-transcript")
        .disabled(importing || transcriptions.isBusy(episode.id) || backups.activity[episode.id] != nil)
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
                    Button { restoringBackup = backups.remote[id] } label: { Label("Use the backup’s title and transcript", systemImage: "icloud.and.arrow.down") }
                }
                Button { removingBackup = backups.remote[id] } label: { Label("Remove backup", systemImage: "icloud.slash") }
            case .backedUp:
                Button { removingBackup = backups.remote[id] } label: { Label("Remove backup", systemImage: "icloud.slash") }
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

    private func add(_ urls: [URL], to target: LocalPodcastEpisode?) {
        guard !urls.isEmpty, !importing else { return }
        importError = nil
        importing = true
        Task {
            defer { importing = false; attachingID = nil }
            if let target {
                do {
                    attachingID = target.id
                    let hash = library.transcriptHash(target.id)
                    let file = try await LocalTranscriptImport.read(urls[0], for: target, audio: library.audioURL(target.id))
                    if let hash { replacement = (file, hash) }
                    else { try install(file) }
                } catch { importError = error.localizedDescription }
                return
            }

            let batch = LocalPodcastImport(urls)
            var errors = [String]()
            if !batch.unmatched.isEmpty {
                let names = batch.unmatched.prefix(3).map(\.lastPathComponent).joined(separator: ", ")
                errors.append("Unmatched files (\(batch.unmatched.count)): \(names). Select one transcript per recording with a matching filename. For a recording already here, choose Import transcript or More → Replace transcript.")
            }
            // Copy one recording at a time so a folder of large episodes does not
            // open every file at once. A bad transcript never discards good audio.
            for item in batch.recordings {
                do {
                    let episode = try await library.importAudio(from: item.audio)
                    if let url = item.transcript {
                        attachingID = episode.id
                        defer { attachingID = nil }
                        do { try install(try await LocalTranscriptImport.read(url, for: episode, audio: library.audioURL(episode.id))) }
                        catch { errors.append("Audio added. “\(url.lastPathComponent)”: \(error.localizedDescription)") }
                    } else if transcriptions.isSupported, batch.unmatched.isEmpty {
                        transcriptionOffer.append(episode.id)
                        offeredAtImport.insert(episode.id)
                    }
                } catch {
                    errors.append("“\(item.audio.lastPathComponent)”: \(error.localizedDescription)")
                }
            }
            if !errors.isEmpty { importError = errors.prefix(4).joined(separator: "\n") }
        }
    }

    private func install(_ file: LocalTranscriptImport, replacing hash: String? = nil) throws {
        let id = file.episode.id
        guard !transcriptions.isBusy(id), backups.activity[id] == nil else { throw TranscriptImportError.changed }
        try library.installTranscript(file, replacing: hash)
        transcriptions.cancel(id) // Clear a previous speech recognition error.
        offeredAtImport.remove(id)
        transcriptionOffer.removeAll { $0 == id }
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
