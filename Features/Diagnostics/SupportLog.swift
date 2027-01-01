// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The report can only contain fixed event names and relative times. Never pass
/// errors, filenames, identifiers, entered text or the raw system log into it.
nonisolated final class SupportLog: @unchecked Sendable {
    enum Event: String, Sendable {
        case appStarted = "App launched"
        case foreground = "App active"
        case background = "App backgrounded"
        case memoryPressure = "Memory warning"
        case pageReloaded = "Web view process ended; reload requested"
        case pageDeferred = "Web view process ended; reload deferred"
        case mangaOpened = "Manga reader shown"
        case bookOpened = "Book reader shown"
        case podcastOpened = "Podcast opened"
        case podcastMissing = "Podcast media unavailable"
        case podcastPaused = "Podcast paused"
        case podcastSeeked = "Podcast seek"
        case syncStarted = "Sync started"
        case syncFinished = "Sync completed"
        case syncFailed = "Sync encountered errors"
        case syncCancelled = "Sync cancelled"
        case syncOffline = "Sync offline"
        case videoOpened = "Video opened"
        case videoPlayed = "Video play requested"
        case videoPaused = "Video pause requested"
        case videoSeeked = "Video seek requested"
        case videoSuspended = "Video suspended"
        case videoResumed = "Video resumed"
        case videoStalled = "Video stalled"
        case videoRecovered = "Video recovered"
        case videoFailed = "Video playback failed"
        case reportOpened = "Report opened"
    }

    struct Snapshot: Sendable {
        private let lines: [String]
        private let source: SupportLog
        private let generation: UInt64
        var isCurrent: Bool { source.lock.withLock { generation == source.generation } }

        fileprivate init(source: SupportLog, generation: UInt64, entries: [(Date, Event)], now: Date) {
            self.source = source
            self.generation = generation
            lines = entries.compactMap { time, event in
                let age = now.timeIntervalSince(time)
                guard age >= 0, age < 86400 else { return nil }
                return "-\(Int(age))s  \(event.rawValue)"
            }
        }

        /// A fixed tail keeps an interrupted PUT identical even if more events arrive.
        /// Never truncate a person's message or split a log line to fit the server limit.
        func attachment(for message: String) -> String? {
            guard isCurrent else { return nil }
            let header = "--- Seiun diagnostics ---\n"
            var room = 4_000 - message.unicodeScalars.count - (message.isEmpty ? 0 : 2) - header.utf8.count
            var count = 0
            for line in lines.reversed() {
                let cost = line.utf8.count + (count == 0 ? 0 : 1)
                guard cost <= room else { break }
                count += 1
                room -= cost
            }
            guard count >= min(2, lines.count) else { return nil }
            return header + lines.suffix(count).joined(separator: "\n")
        }
    }

    static let shared = SupportLog()
    private let lock = NSLock()
    private var entries: [(Date, Event)] = []
    static let capacity = 64

    static func record(_ event: Event) { shared.append(event) }

    func append(_ event: Event, at time: Date = Date()) {
        lock.withLock {
            if entries.count == Self.capacity { entries.removeFirst() }
            entries.append((time, event))
        }
    }

    // Reports can stay open while the user changes the connected library.
    private var generation: UInt64 = 0

    func resetForAccountChange() {
        lock.withLock {
            entries.removeAll()
            generation &+= 1
        }
    }

    func snapshot(now: Date = Date()) -> Snapshot {
        let (recent, session) = lock.withLock { (entries, generation) }
        return Snapshot(source: self, generation: session, entries: recent + [(now, .reportOpened)], now: now)
    }
}
