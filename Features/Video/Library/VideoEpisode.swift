// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os
import ViewerCore

/// Display metadata only. File and Book Sync keys always use the movie fingerprint.
nonisolated struct VideoEpisode: Equatable, Sendable {
    var show: String?
    var season: Int?
    var episode: Int?

    var showKey: String? { show?.isEmpty == false ? show?.lowercased().precomposedStringWithCanonicalMapping : nil }
    var isValid: Bool {
        let name = show ?? ""
        return name.utf8.count <= 256 && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && (0...9999).contains(season ?? 0) && (0...9999).contains(episode ?? 0)
            && (!name.isEmpty || (season == nil && episode == nil))
    }

    /// What the name says on its own. "Show 12" can also be a film, so it says nothing without neighbours.
    static func inferred(_ title: String) -> Self {
        VideoNames.read([title])[0]
    }
}

/// Reads shows and episodes from names, with the rules of the shared core. The other videos on this device
/// and in Book Sync are the neighbours that turn "Show 12" from a film into an episode.
nonisolated enum VideoNames {
    enum Source { case device, bookSync }

    private struct Known {
        var names: [Source: [Name]] = [:]
        var episodes: [String: VideoEpisode] = [:]
    }
    private struct Name: Equatable {
        let title: String
        let show: String?
    }
    private struct Request: Encodable {
        let titles: [String]
        let shows: [String]
        let doubtful: Bool
    }
    private struct Found: Decodable {
        let show: String
        let season: Int?
        let episode: Int
    }
    private static let known = OSAllocatedUnfairLock(initialState: Known())

    /// `doubtful` also answers names that can belong to a film, for a form that a person can correct.
    static func read(_ titles: [String], shows: [String] = [], doubtful: Bool = false) -> [VideoEpisode] {
        guard !titles.isEmpty else { return [] }
        // Files from a Mac can store が as two characters. The core compares names as they are given.
        let request = Request(titles: titles.map(\.precomposedStringWithCanonicalMapping),
                              shows: shows.map(\.precomposedStringWithCanonicalMapping), doubtful: doubtful)
        let found: [Found?]? = try? SharedCore.call("videos.episodes", request)
        // Never expected to fail. Videos without a show stay in the list by their title.
        guard let found, found.count == titles.count else { return titles.map { _ in VideoEpisode() } }
        return found.map { found in
            let info = found.map { VideoEpisode(show: $0.show, season: $0.season, episode: $0.episode) }
            return info.flatMap { $0.isValid ? $0 : nil } ?? VideoEpisode()
        }
    }

    /// Call it with the whole list, before anything reads names from it.
    static func learn(_ items: [some VideoShowItem], from source: Source) {
        let names = items.map { Name(title: $0.title, show: $0.show) }
        known.withLock { known in
            guard known.names[source] != names else { return }
            known.names[source] = names
            let all = known.names.values.joined()
            let titles = Array(Set(all.filter { $0.show == nil }.map(\.title)))
            let shows = Array(Set(all.compactMap(\.show)))
            known.episodes = Dictionary(uniqueKeysWithValues: zip(titles, read(titles, shows: shows)))
        }
    }

    static func episode(_ title: String) -> VideoEpisode {
        known.withLock { known in
            if let episode = known.episodes[title] { return episode }
            let episode = VideoEpisode.inferred(title)
            known.episodes[title] = episode
            return episode
        }
    }
}

nonisolated protocol VideoShowItem: Identifiable, Sendable where ID == String {
    var title: String { get }
    var show: String? { get }
    var season: Int? { get }
    var episode: Int? { get }
}

nonisolated extension VideoShowItem {
    /// Absent metadata is a legacy title. An explicit empty show opts out of inference.
    var episodeInfo: VideoEpisode {
        guard let show else { return VideoNames.episode(title) }
        return show.isEmpty ? VideoEpisode() : VideoEpisode(show: show, season: season, episode: episode)
    }
}

extension BookSyncVideo: VideoShowItem {}
extension LocalMovie: VideoShowItem {}

nonisolated struct VideoShowGroup<Item: VideoShowItem>: Identifiable {
    let id: String
    let name: String?
    let items: [Item]

    static func group(_ entries: [Item]) -> [Self] {
        let grouped = Dictionary(grouping: entries.map { ($0, $0.episodeInfo) }) { $0.1.showKey ?? "" }
        return grouped.map { key, members in
            let sorted = members.sorted { lhs, rhs in
                // Keep extras browsable after every numbered season.
                if (lhs.1.episode == nil) != (rhs.1.episode == nil) { return lhs.1.episode != nil }
                let a = (lhs.1.season ?? 1, lhs.1.episode ?? Int.max)
                let b = (rhs.1.season ?? 1, rhs.1.episode ?? Int.max)
                if a != b { return a < b }
                let byTitle = lhs.0.title.localizedStandardCompare(rhs.0.title)
                return byTitle == .orderedSame ? lhs.0.id < rhs.0.id : byTitle == .orderedAscending
            }
            return Self(id: key, name: sorted.first?.1.show, items: sorted.map(\.0))
        }.sorted {
            if $0.id.isEmpty != $1.id.isEmpty { return $1.id.isEmpty }
            return $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
    }
}
