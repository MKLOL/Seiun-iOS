// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Video transfers are always explicit. Opening this sheet lists only metadata.
struct VideoBookSyncView: View {
    let library: VideoLibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var remote: [BookSyncVideo] = []
    @State private var missingCopies = Set<String>()
    @State private var failure: String?
    @State private var candidate: LocalMovie?
    @State private var operation: Task<Void, Never>?
    @State private var activeID: UUID?
    @State private var activity: String?
    @State private var progress = 0.0
    @State private var loaded = false
    @State private var settings = HttpSyncSettingsStore.shared

    private var onDevice: [LocalMovie] {
        library.movies.filter { !missingCopies.contains($0.id) }
    }

    private var available: [BookSyncVideo] {
        let installed = Set(onDevice.map(\.id))
        return remote.filter { !installed.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                if !settings.isConfigured {
                    Section {
                        NavigationLink("Connect private library") { HttpSyncSettingsView() }
                    } footer: {
                        Text("Connect your Book Sync account to transfer a video, its Japanese subtitles and its translated SRT together.")
                    }
                } else {
                    if let activity {
                        Section {
                            if progress > 0 { ProgressView(activity, value: progress) }
                            else { ProgressView(activity) }
                            Button("Cancel", role: .cancel) { cancel() }
                        }
                    }
                    if let failure {
                        Section {
                            Text(failure)
                            Button("Retry listing") { refresh() }
                        }
                    }
                    Section("In Book Sync") {
                        if loaded && available.isEmpty { Text("No other videos to download.").foregroundStyle(.secondary) }
                        ForEach(available) { item in
                            Button { download(item) } label: {
                                Label {
                                    VStack(alignment: .leading) {
                                        Text(item.title)
                                        if missingCopies.contains(item.id) {
                                            Text("Restore missing video").font(.caption).foregroundStyle(.secondary)
                                        }
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                } icon: { Image(systemName: "icloud.and.arrow.down") }
                            }
                            .accessibilityLabel("Download \(item.title)")
                        }
                    }
                    .disabled(operation != nil)
                    if !onDevice.isEmpty {
                        Section {
                            ForEach(onDevice) { movie in
                                Button { candidate = movie } label: {
                                    Label {
                                        VStack(alignment: .leading) {
                                            Text(movie.title)
                                            if remote.contains(where: { $0.id == movie.id }) {
                                                Text("In Book Sync").font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                    } icon: { Image(systemName: "icloud.and.arrow.up") }
                                }
                                .accessibilityLabel("Upload \(movie.title)")
                                .accessibilityValue(remote.contains(where: { $0.id == movie.id }) ? "In Book Sync" : "Local copy")
                            }
                        } header: { Text("On this device") } footer: {
                            Text("Each upload needs a video, Japanese subtitles and a translated SRT. Leave this screen open until the transfer finishes.")
                        }
                        .disabled(operation != nil)
                    }
                }
            }
            .navigationTitle("Book Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(operation != nil) }
                if settings.isConfigured {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Refresh", systemImage: "arrow.clockwise") { refresh() }.disabled(operation != nil)
                    }
                }
            }
            .confirmationDialog("Upload “\(candidate?.title ?? "")” to Book Sync?",
                                isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }),
                                titleVisibility: .visible, presenting: candidate) { movie in
                Button("Upload all three files") { upload(movie) }
            } message: { _ in
                Text("Anyone using this library can download the video and both subtitle files. Uploading again updates the library copy.")
            }
            .interactiveDismissDisabled(operation != nil)
            .onChange(of: settings.currentConfig().generation, initial: true) { _, _ in
                cancel()
                candidate = nil
                remote = []
                missingCopies = []
                loaded = false
                failure = nil
                if settings.isConfigured { refresh() }
            }
            .onDisappear { cancel() }
        }
    }

    private func cancel() {
        operation?.cancel()
        if let activeID { ScreenAwake.set(.videoTransfer(activeID), false) }
        activeID = nil
        operation = nil
        activity = nil
    }

    private func run(_ title: String, keepAwake: Bool = false,
                     work: @escaping @MainActor (BookSyncVideoStore, HttpSyncConfig, UUID) async throws -> Void) {
        let config = settings.currentConfig()
        guard config.isConfigured, operation == nil else { return }
        let id = UUID()
        activeID = id
        activity = title
        failure = nil
        progress = 0
        let store = BookSyncVideoStore(transport: HttpSyncKvClient(baseURL: config.baseURL, bearerToken: config.token))
        // A cancelled transfer can still be unwinding while its replacement is active.
        if keepAwake { ScreenAwake.set(.videoTransfer(id), true) }
        operation = Task {
            defer {
                if keepAwake { ScreenAwake.set(.videoTransfer(id), false) }
                if activeID == id {
                    operation = nil
                    activeID = nil
                    activity = nil
                }
            }
            do {
                try Task.checkCancellation()
                try await work(store, config, id)
            } catch {
                guard activeID == id, settings.currentConfig() == config, !Task.isCancelled else { return }
                failure = error.localizedDescription.replacingOccurrences(of: config.token, with: "••••")
                settings.rejectIfUnauthorized((error as? HttpSyncError)?.statusCode, for: config)
            }
        }
    }

    private func refresh() {
        run("Checking Book Sync…") { store, config, id in
            let entries = try await store.list()
            let missing = await VideoLibraryStore.missingCopies(in: library.movies, root: library.root)
            guard activeID == id, settings.currentConfig() == config else { return }
            missingCopies = missing
            remote = entries
            loaded = true
        }
    }

    private func report(_ id: UUID) -> BookSyncVideoStore.Progress {
        { fraction in Task { @MainActor in if activeID == id { progress = fraction } } }
    }

    private func upload(_ movie: LocalMovie) {
        run("Uploading \(movie.title)…", keepAwake: true) { store, config, id in
            let files = try await library.transferSource(for: movie)
            guard activeID == id, settings.currentConfig() == config else { return }
            let entry = try await store.upload(files, progress: report(id))
            guard activeID == id, settings.currentConfig() == config else { return }
            remote.removeAll { $0.id == entry.id }
            remote.append(entry)
            await library.progressSync.refresh(library, id: movie.id)
        }
    }

    private func download(_ item: BookSyncVideo) {
        run("Downloading \(item.title)…", keepAwake: true) { store, config, id in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(StorageCleanup.videoSessionPrefix + id.uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let download = try await store.download(item, to: folder, progress: report(id))
            try await library.install(download) { activeID == id && settings.currentConfig() == config }
            if activeID == id { missingCopies.remove(item.id) }
            await library.progressSync.refresh(library, id: item.id)
        }
    }
}
