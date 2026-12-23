// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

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

    /// Older releases used titles such as "Frieren-e13" and "Show S01E03".
    /// Require an episode marker or a numbered suffix, avoiding years and video dimensions.
    private static let markedTitle = try! NSRegularExpression(
        pattern: #"^(.+?)[ ._-]+(?:s([0-9]{1,4})[ ._-]*)?e(?:p(?:isode)?)?[ ._-]*([0-9]{1,4})(?:[ ._-]+.*)?$"#,
        options: .caseInsensitive
    )
    private static let dashedTitle = try! NSRegularExpression(pattern: #"^(.+?) +[-–—] +([0-9]{1,3})(?:[ ._-]+.*)?$"#)
    private static let numberedTitle = try! NSRegularExpression(pattern: #"^(.+?)[ ._-]+([0-9]{1,3})(?:[ ._-]+.*)?$"#)

    static func inferred(_ title: String) -> Self {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(text.startIndex..., in: text)
        // Prefer explicit markers, then dashed numbers, before bare numbers in names like "Mob Psycho 100".
        let marked = markedTitle.firstMatch(in: text, range: range)
        guard let match = marked ?? dashedTitle.firstMatch(in: text, range: range)
                ?? numberedTitle.firstMatch(in: text, range: range),
              let titleRange = Range(match.range(at: 1), in: text) else { return Self() }
        func number(_ index: Int) -> Int? {
            Range(match.range(at: index), in: text).flatMap { Int(text[$0]) }
        }
        let name = text[titleRange].trimmingCharacters(in: .whitespaces)
        let info = marked == nil ? Self(show: name, episode: number(2)) : Self(show: name, season: number(2), episode: number(3))
        return info.isValid ? info : Self()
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
        guard let show else { return .inferred(title) }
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
