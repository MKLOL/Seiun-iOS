import Foundation

/// One small record per movie and installation. Seek direction is immaterial;
/// an intentional rewind is just as much a new position as reaching the credits.
public struct VideoProgress: Codable, Comparable, Sendable {
    public static let prefix = "sync/maps/video-progress/v1/"
    public static let maximumBytes = 4096
    public let positionMs: Int64
    public let durationMs: Int64
    public let updatedAtMs: Int64

    public init(positionMs: Int64, durationMs: Int64, updatedAtMs: Int64) {
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.updatedAtMs = updatedAtMs
    }

    public static func < (a: Self, b: Self) -> Bool {
        (a.updatedAtMs, a.positionMs, a.durationMs) < (b.updatedAtMs, b.positionMs, b.durationMs)
    }

    public func valid(at date: Date = Date()) -> Bool {
        positionMs >= 0 && positionMs <= Int32.max && durationMs >= 0 && durationMs <= Int32.max
            && (durationMs == 0 || positionMs <= durationMs)
            && updatedAtMs > 0 && Double(updatedAtMs) <= date.timeIntervalSince1970 * 1000 + 86_400_000
    }

    public static func saved(_ state: MovieState) -> Self? {
        guard let position = Int64(exactly: (state.position.value * 1000).rounded()),
              let duration = Int64(exactly: (state.duration.value * 1000).rounded()),
              let time = Int64(exactly: (state.position.date.timeIntervalSince1970 * 1000).rounded()) else { return nil }
        let point = Self(positionMs: position, durationMs: duration, updatedAtMs: time)
        return point.valid() ? point : nil
    }

    public func apply(to state: inout MovieState) {
        let date = Date(timeIntervalSince1970: Double(updatedAtMs) / 1000)
        state.position = Versioned(Double(positionMs) / 1000, date: date, writer: "book-sync")
        if durationMs > 0 || state.duration.value < state.position.value {
            state.duration = Versioned(Double(durationMs) / 1000, date: date, writer: "book-sync")
        }
    }

    public static func resumeTime(_ state: MovieState) -> Double {
        state.duration.value > 0 && state.position.value >= state.duration.value - 1 ? 0 : state.position.value
    }

    public static func movieID(_ key: String) -> String? {
        guard key.hasPrefix(prefix), key.hasSuffix(".json") else { return nil }
        let path = key.dropFirst(prefix.count).dropLast(5).split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 2, path[0].utf8.count == 64, path[1].utf8.count == 32,
              path[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              path[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return String(path[0])
    }
}
