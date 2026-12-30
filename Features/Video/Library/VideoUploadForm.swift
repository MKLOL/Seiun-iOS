// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct VideoUploadForm: View {
    private enum Choice: Hashable {
        case standalone, new, existing(String)
    }

    let library: VideoLibraryStore
    let movie: LocalMovie
    @Environment(\.dismiss) private var dismiss
    @State private var choice: Choice
    @State private var name = ""
    @State private var season: String
    @State private var episode: String
    @State private var decided: Bool
    private let suggestion: VideoEpisode

    /// What to start with, and whether a person or the names have said if the video belongs to a show.
    static func suggestion(for movie: LocalMovie, remote: [BookSyncVideo]) -> (info: VideoEpisode, decided: Bool) {
        let entry = remote.first { $0.id == movie.id }
        let info = entry?.episodeInfo ?? movie.episodeInfo
        return (info, info.showKey != nil || (entry == nil ? movie.show : entry?.show) != nil)
    }

    /// Without a decision the entry leaves the show open. An empty name would say "belongs to no show" on
    /// every device, only because no other episode is known yet.
    static func standalone(decided: Bool) -> VideoEpisode {
        VideoEpisode(show: decided ? "" : nil)
    }

    init(library: VideoLibraryStore, movie: LocalMovie) {
        self.library = library
        self.movie = movie
        let (info, decided) = Self.suggestion(for: movie, remote: library.videoTransfers.remote)
        suggestion = info.showKey == nil ? VideoNames.read([movie.title], doubtful: true)[0] : VideoEpisode()
        _decided = State(initialValue: decided)
        _choice = State(initialValue: info.showKey.map(Choice.existing) ?? .standalone)
        _season = State(initialValue: info.season.map(String.init) ?? "")
        _episode = State(initialValue: info.episode.map(String.init) ?? "")
    }

    private var shows: [String: String] {
        var result: [String: String] = [:]
        for entry in library.movies.map(\.episodeInfo) + library.videoTransfers.remote.map(\.episodeInfo) {
            if let key = entry.showKey { result[key] = entry.show }
        }
        return result
    }

    private var assignment: VideoEpisode? {
        let show: String
        switch choice {
        case .standalone: return Self.standalone(decided: decided)
        case .existing(let key): show = shows[key] ?? ""
        case .new: show = name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !show.isEmpty, season.isEmpty || Int(season) != nil, episode.isEmpty || Int(episode) != nil else { return nil }
        let info = VideoEpisode(show: show, season: Int(season), episode: Int(episode))
        return info.isValid ? info : nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(movie.title).font(.headline)
                    Picker("Show", selection: $choice) {
                        Text("Standalone video").tag(Choice.standalone)
                        Text("New show…").tag(Choice.new)
                        ForEach(shows.keys.sorted(), id: \.self) { key in
                            Text(shows[key] ?? key).tag(Choice.existing(key))
                        }
                    }
                    .accessibilityIdentifier("video-upload-show")
                    .onChange(of: choice) { _, value in
                        decided = true
                        if value == .new {
                            if name.isEmpty { name = suggestion.show ?? "" }
                            season = suggestion.season.map(String.init) ?? ""
                            episode = suggestion.episode.map(String.init) ?? "1"
                        } else if case .existing(let key) = value {
                            let known = library.videoTransfers.remote.filter { $0.id != movie.id && $0.episodeInfo.showKey == key }
                            let latest = known.compactMap { $0.episodeInfo.season }.max()
                            season = latest.map(String.init) ?? ""
                            let episodes = known.map(\.episodeInfo).filter { ($0.season ?? 1) == (latest ?? 1) }
                            episode = String((episodes.compactMap(\.episode).max() ?? 0) + 1)
                        }
                    }
                    if choice == .new {
                        TextField("Show name", text: $name).accessibilityIdentifier("video-upload-name")
                    }
                    if choice != .standalone {
                        LabeledContent("Season") {
                            TextField("Optional", text: $season).keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing).accessibilityIdentifier("video-upload-season")
                        }
                        LabeledContent("Episode") {
                            TextField("Optional", text: $episode).keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing).accessibilityIdentifier("video-upload-episode")
                        }
                        if assignment == nil && !(choice == .new && name.isEmpty) {
                            Text("Enter a short show name and numbers from 0 to 9999.").foregroundStyle(.red)
                        }
                    }
                    SeiunWebsite.account.link("Check Book Sync storage")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Accounts you create include 500 MB. Check that the video and both subtitle files fit. An interrupted upload keeps completed parts so you can resume it.")
                        Text("Anyone using this library can download the video, Japanese subtitles and translated SRT. Uploading again updates the library copy.")
                    }
                }
            }
            .seiunSettingsScreen()
            .navigationTitle("Upload video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Upload") {
                        guard let assignment else { return }
                        library.videoTransfers.enqueue(.upload(movie, assignment), in: library)
                        dismiss()
                    }
                    .disabled(assignment == nil)
                    .accessibilityIdentifier("video-upload-confirm")
                }
            }
        }
    }
}
