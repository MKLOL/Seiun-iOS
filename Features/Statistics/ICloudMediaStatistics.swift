// SPDX-License-Identifier: GPL-3.0-or-later

import CloudKit
import CryptoKit
import Foundation
import UIKit

/// One snapshot per medium with cumulative counters per installation. Repeated
/// downloads never become new local activity. A record has no session, title,
/// movie identifier, transcript, tap content or playback position.
nonisolated struct MediaStatisticsSnapshot: Codable, Equatable, Sendable {
    var version = 1
    var sources: [String: MediaStudy.Totals] = [:]

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 900_000,
              let snapshot = try? JSONDecoder().decode(Self.self, from: data),
              snapshot.version == 1, snapshot.sources.count <= 128,
              snapshot.sources.allSatisfy({ UUID(uuidString: $0.key) != nil && $0.value.valid })
        else { throw ICloudStatisticsError.invalidData }
        return snapshot
    }

    func encoded() throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard data.count <= 900_000, sources.count <= 128 else { throw ICloudStatisticsError.invalidData }
        return data
    }

    /// A stale retry from this same device can race a newer save. Preserve
    /// cumulative maxima rather than applying deltas or replacing newer totals.
    mutating func include(_ local: MediaStudy.Totals, source: String) {
        guard local != MediaStudy.Totals() else { return }
        guard var old = sources[source] else { sources[source] = local; return }
        old.lifetime.keepMaximum(local.lifetime)
        for (day, counts) in local.days {
            old.days[day, default: MediaStudyCounts()].keepMaximum(counts)
        }
        for (day, watched) in local.earlierPlayback ?? [:] { old.archive(watched, day: day) }
        // An archived day can race an older detailed copy after a restore
        // or time-zone change. Count each writer's playback just once.
        if let archived = old.earlierPlayback {
            for day in old.days.keys.filter({ archived[$0] != nil }) {
                if let detail = old.days.removeValue(forKey: day) { old.archive(detail.watched, day: day) }
            }
        }
        if old.days.count > MediaStudy.retainedDays {
            for day in old.days.keys.sorted().dropLast(MediaStudy.retainedDays) {
                if let removed = old.days.removeValue(forKey: day) { old.archive(removed.watched, day: day) }
            }
        }
        old.includePreferencesAndBaseline(local)
        sources[source] = old
    }

    mutating func include(_ other: Self) {
        for (id, totals) in other.sources { include(totals, source: id) }
    }

    /// Combine dates before applying the daily goal, so five minutes on each
    /// of two devices can earn one ten-minute day.
    @MainActor func combined(with local: Self) -> MediaStudy.Totals {
        var all = self
        all.include(local)
        var result = MediaStudy.Totals()
        var histories: [String] = []
        for key in all.sources.keys.sorted() {
            guard let row = all.sources[key] else { continue }
            result.lifetime.add(row.lifetime)
            for (day, counts) in row.days { result.days[day, default: MediaStudyCounts()].add(counts) }
            if let archived = row.earlierPlayback {
                if result.earlierPlayback == nil { result.earlierPlayback = [:] }
                result.earlierPlayback?.merge(archived, uniquingKeysWith: +)
            }
            result.includePreferencesAndBaseline(row)
            if let history = row.goalHistory, !history.isEmpty { histories.append(history) }
        }
        if !histories.isEmpty,
           let merged = try? HoshiCore.call("streak.merge-goals", payload: ["histories": histories]) as? [String: Any],
           let history = merged["history"] as? String, let minutes = merged["minutes"] as? Int, (1...600).contains(minutes) {
            result.goalHistory = history
            result.goalMinutes = minutes
        }
        return result
    }
}

/// Quick Start restores the original device's totals AND defaults. Freeze
/// that baseline once. Only subsequent activity belongs to the new writer.
/// This local metadata, including vendor identity, never enters CloudKit.
nonisolated struct MediaStatisticsWriter: Codable {
    private var source = UUID().uuidString
    private var vendor: String?
    private var inherited = MediaStatisticsSnapshot()

    /// A legacy backup copied to two devices before media sync shipped has
    /// no media writer ID. Give identical inherited snapshots the same source
    /// only when an earlier installation identifier was also restored.
    mutating func attach(vendor id: String, local: MediaStudy.Totals, legacyID: String? = nil) -> Bool {
        guard vendor != id else { return false }
        if vendor == nil, local != .init(), let legacyID, UUID(uuidString: legacyID) != nil {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(local) {
                let digest = SHA256.hash(data: Data(legacyID.utf8) + data)
                let key = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)).uuidString }
                inherited.include(local, source: key)
            }
        } else if vendor != nil {
            inherited = contribution(local)
            source = UUID().uuidString
        }
        vendor = id
        return true
    }

    func contribution(_ local: MediaStudy.Totals) -> MediaStatisticsSnapshot {
        var result = inherited
        var new = local
        for previous in inherited.sources.values {
            new.lifetime.subtract(previous.lifetime)
            for (day, counts) in previous.days {
                if new.days[day] != nil {
                    new.days[day]?.subtract(counts)
                    if new.days[day] == MediaStudyCounts() { new.days[day] = nil }
                } else {
                    new.subtractArchived(counts.watched, day: day)
                }
            }
            for (day, watched) in previous.earlierPlayback ?? [:] { new.subtractArchived(watched, day: day) }
        }
        result.include(new, source: source)
        return result
    }
}

private nonisolated extension MediaStudyCounts {
    mutating func subtract(_ other: Self) {
        watched = max(0, watched - other.watched)
        studied = max(0, studied - other.studied)
        cues = max(0, cues - other.cues)
        lookups = max(0, lookups - other.lookups)
        translations = max(0, translations - other.translations)
    }

    mutating func keepMaximum(_ other: Self) {
        watched = max(watched, other.watched)
        studied = max(studied, other.studied)
        cues = max(cues, other.cues)
        lookups = max(lookups, other.lookups)
        translations = max(translations, other.translations)
    }
}

private nonisolated extension MediaStudy.Totals {
    mutating func archive(_ seconds: Double, day: String) {
        guard seconds > 0 else { return }
        if earlierPlayback == nil { earlierPlayback = [:] }
        let prior = earlierPlayback?[day] ?? 0
        earlierPlayback?[day] = max(prior, seconds)
    }

    mutating func subtractArchived(_ seconds: Double, day: String) {
        guard let value = earlierPlayback?[day] else { return }
        earlierPlayback?[day] = value > seconds ? value - seconds : nil
    }

    mutating func includePreferencesAndBaseline(_ other: Self) {
        if let incoming = other.earlier, incoming.lastDay > (earlier?.lastDay ?? "") {
            earlier = incoming
        }
        if other.goalMinutes != nil && (goalMinutes == nil || (other.goalUpdatedAt ?? 0) > (goalUpdatedAt ?? 0)) {
            goalUpdatedAt = other.goalUpdatedAt
            goalMinutes = other.goalMinutes
            goalHistory = other.goalHistory
        }
    }
}

nonisolated protocol MediaStatisticsTransport: Sendable {
    func account() async throws -> String
    func exchange(_ local: MediaStatisticsSnapshot, kind: MediaStudyKind,
                  account: String) async throws -> MediaStatisticsSnapshot
}

extension ICloudStatisticsDatabase: MediaStatisticsTransport {
    /// Use the already provisioned Bytes field in the private default zone.
    /// Reading scans its own custom zone and never sees media payloads.
    func exchange(_ local: MediaStatisticsSnapshot, kind: MediaStudyKind,
                  account expected: String) async throws -> MediaStatisticsSnapshot {
        let id = CKRecord.ID(recordName: "media-statistics-v1-" + kind.rawValue + "-" + expected)
        for attempt in 0...3 {
            try Task.checkCancellation()
            let fetched: CKRecord?
            do {
                fetched = try await withConfiguredDatabase { try await $0.record(for: id) }
            } catch let error as CKError where error.code == .unknownItem {
                fetched = nil
            }
            let old: MediaStatisticsSnapshot
            if let fetched {
                guard fetched.recordType == Self.type, let data = fetched["payload"] as? Data else {
                    throw ICloudStatisticsError.invalidData
                }
                old = try MediaStatisticsSnapshot.decode(data)
            } else {
                old = MediaStatisticsSnapshot()
            }
            let record = fetched ?? CKRecord(recordType: Self.type, recordID: id)
            var next = old
            next.include(local)
            guard next != old else { return old }
            record["payload"] = try next.encoded() as NSData
            guard try await account() == expected else { throw ICloudStatisticsError.accountChanged }
            try Task.checkCancellation()
            do {
                let reply = try await withConfiguredDatabase { db in
                    try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
                }
                guard let saved = reply.saveResults[id] else { throw ICloudStatisticsError.invalidData }
                _ = try saved.get()
                return next
            } catch let error as CKError where error.code == .serverRecordChanged && attempt < 3 {
                // Refetch the winner and merge both devices before retrying.
                continue
            }
        }
        throw ICloudStatisticsError.unavailable
    }
}

@MainActor @Observable final class ICloudMediaStatistics {
    private let kind: MediaStudyKind
    private let defaults: UserDefaults
    private let makeCloud: () -> any MediaStatisticsTransport
    private var accountKey: String { "privateMediaStatistics." + kind.rawValue + ".account" }
    @ObservationIgnored private var writer: MediaStatisticsWriter
    @ObservationIgnored private var freshWriter: Bool
    @ObservationIgnored private var needsRetry = false
    private(set) var working = false
    private(set) var enabled: Bool
    private(set) var message = ""
    private(set) var snapshot = MediaStatisticsSnapshot()
    @ObservationIgnored weak var study: MediaStudy?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var delayed: Task<Void, Never>?
    @ObservationIgnored private var changedDuringSync = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var accountObserver: NSObjectProtocol?
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?

    init(kind: MediaStudyKind, defaults: UserDefaults, notifications: NotificationCenter = .default,
         makeCloud: @escaping () -> any MediaStatisticsTransport = { ICloudStatisticsDatabase() }) {
        self.kind = kind
        self.defaults = defaults
        self.makeCloud = makeCloud
        let prefix = "privateMediaStatistics." + kind.rawValue
        enabled = defaults.string(forKey: prefix + ".account") != nil
        freshWriter = defaults.data(forKey: prefix + ".writer") == nil
        writer = defaults.data(forKey: prefix + ".writer")
            .flatMap { try? PropertyListDecoder().decode(MediaStatisticsWriter.self, from: $0) } ?? MediaStatisticsWriter()
        if defaults.data(forKey: prefix + ".writer") == nil,
           let encoded = try? PropertyListEncoder().encode(writer) {
            defaults.set(encoded, forKey: prefix + ".writer")
        }
        foregroundObserver = notifications.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushPending() }
        }
        accountObserver = notifications.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.accountChanged() }
        }
    }

    func loaded(_ local: MediaStudy.Totals) {
        // Never remap counters a previous launch may already have shared,
        // including a first launch before the vendor identifier was available.
        let oldID = freshWriter ? (defaults.string(forKey: VideoDefaults.writerKey) ?? defaults.string(forKey: "statistics.deviceId")) : nil
        freshWriter = false
        if let id = UIDevice.current.identifierForVendor?.uuidString, writer.attach(vendor: id, local: local, legacyID: oldID),
           let encoded = try? PropertyListEncoder().encode(writer) {
            defaults.set(encoded, forKey: "privateMediaStatistics." + kind.rawValue + ".writer")
        }
        if enabled { synchronize() }
    }

    /// Both transports use one installation identity. Publish only the local
    /// contribution and merge independent provider results only for display.
    func contribution(_ local: MediaStudy.Totals) -> MediaStatisticsSnapshot {
        writer.contribution(local)
    }

    func projected(_ local: MediaStudy.Totals, book: MediaStatisticsSnapshot = .init()) -> MediaStudy.Totals {
        var merged = snapshot
        merged.include(book)
        return merged.combined(with: contribution(local))
    }

    private func cancel() {
        generation &+= 1
        running?.cancel()
        delayed?.cancel()
        running = nil
        delayed = nil
        working = false
        changedDuringSync = false
        needsRetry = false
    }

    private func publish(_ value: MediaStatisticsSnapshot) {
        guard snapshot != value else { return }
        snapshot = value
        study?.invalidateProjection()
    }

    func setEnabled(_ value: Bool) {
        cancel()
        enabled = value
        message = ""
        defaults.removeObject(forKey: accountKey)
        publish(.init())
        if value { synchronize(authorize: true) }
    }

    private func accountChanged() {
        guard enabled else { return }
        setEnabled(false)
        message = ICloudStatisticsError.accountChanged.localizedDescription
    }

    func flushPending() {
        if delayed != nil || needsRetry { synchronize() }
    }

    /// A periodic disk checkpoint during playback should not turn into a
    /// network request on every player tick. Closing flushes the last change.
    func localChanged(flush: Bool) {
        guard enabled else { return }
        if working { changedDuringSync = true; return }
        if flush { synchronize(); return }
        guard delayed == nil else { return }
        delayed = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            self?.synchronize()
        }
    }

    @discardableResult func synchronize(authorize: Bool = false) -> Task<Void, Never>? {
        guard enabled, running == nil, let study, study.canEditGoal else { return running }
        delayed?.cancel()
        delayed = nil
        working = true
        let current = generation
        let local = writer.contribution(study.localTotals)
        needsRetry = false
        running = Task {
            defer {
                if generation == current {
                    working = false
                    running = nil
                    if changedDuringSync {
                        changedDuringSync = false
                        localChanged(flush: true)
                    }
                }
            }
            do {
                let cloud = makeCloud()
                let account = try await cloud.account()
                guard current == generation, !Task.isCancelled else { return }
                if authorize { defaults.set(account, forKey: accountKey) }
                guard defaults.string(forKey: accountKey) == account else { throw ICloudStatisticsError.accountChanged }
                let next = try await cloud.exchange(local, kind: kind, account: account)
                guard try await cloud.account() == account else { throw ICloudStatisticsError.accountChanged }
                guard current == generation, !Task.isCancelled else { return }
                publish(next)
                message = "Last synced " + Date.now.formatted(date: .abbreviated, time: .shortened)
            } catch {
                guard current == generation, !Task.isCancelled else { return }
                if (error as? ICloudStatisticsError) == .accountChanged { accountChanged(); return }
                if defaults.string(forKey: accountKey) == nil { enabled = false }
                needsRetry = enabled
                if (error as? ICloudStatisticsError) == .signedOut {
                    publish(.init())
                    message = "Sign in to iCloud in Settings to sync statistics."
                } else {
                    message = "Couldn’t sync with iCloud. Your local statistics are safe. Try again later."
                }
            }
        }
        return running
    }
}
