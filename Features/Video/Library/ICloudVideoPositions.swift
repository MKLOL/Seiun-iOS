// SPDX-License-Identifier: GPL-3.0-or-later
import CloudKit
import Combine
import Foundation
import SwiftUI
import ViewerCore

/// Only this opaque name and the three integers in VideoProgress reach CloudKit.
/// Keep the private default zone separate from the reading-statistics change feed.
nonisolated struct VideoPositionQuery: Sendable {
    let name: String
    let point: VideoProgress?

    init(id: String, point: VideoProgress?, account: String, book: String?) {
        self.name = "video-position-v1-" + ContentHash.text(account + "\n" + (book ?? "") + "\n" + id)
        self.point = point
    }
}

nonisolated protocol VideoPositionCloud: Sendable {
    func account() async throws -> String
    func exchangePositions(_ rows: [VideoPositionQuery], account: String) async throws -> [String: VideoProgress]
}

extension ICloudStatisticsDatabase: VideoPositionCloud {
    /// One latest record per matching movie, irrespective of the number of
    /// devices or seeks. If a device wins a race, re-read before retrying.
    func exchangePositions(_ rows: [VideoPositionQuery], account expected: String) async throws -> [String: VideoProgress] {
        var pending = rows, result: [String: VideoProgress] = [:]
        for _ in 0..<4 {
            try Task.checkCancellation()
            let ids = pending.map { CKRecord.ID(recordName: $0.name) }
            let records = try await withConfiguredDatabase { try await $0.records(for: ids) }
            var writes: [CKRecord] = [], changed: [VideoPositionQuery] = []
            for (id, row) in zip(ids, pending) {
                guard let fetched = records[id] else { throw ICloudStatisticsError.invalidData }
                let record: CKRecord
                switch fetched {
                case .success(let existing):
                    guard existing.recordType == Self.type, let bytes = existing["payload"] as? Data,
                          bytes.count <= VideoProgress.maximumBytes,
                          let remote = try? JSONDecoder().decode(VideoProgress.self, from: bytes),
                          remote.valid() else { throw ICloudStatisticsError.invalidData }
                    if row.point.map({ $0 <= remote }) ?? true {
                        result[row.name] = remote
                        continue
                    }
                    record = existing
                case .failure(let error):
                    guard (error as? CKError)?.code == .unknownItem else { throw error }
                    record = CKRecord(recordType: Self.type, recordID: id)
                }
                guard let point = row.point, point.valid() else { continue }
                record["payload"] = try JSONEncoder().encode(point) as NSData
                writes.append(record)
                changed.append(row)
            }
            guard !writes.isEmpty else { return result }
            guard try await account() == expected else { throw ICloudStatisticsError.accountChanged }
            try Task.checkCancellation()
            let outgoing = writes
            let saved = try await withConfiguredDatabase {
                try await $0.modifyRecords(saving: outgoing, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
            }
            pending.removeAll()
            for (row, record) in zip(changed, outgoing) {
                guard let reply = saved.saveResults[record.recordID] else { throw ICloudStatisticsError.invalidData }
                do {
                    _ = try reply.get()
                    result[row.name] = row.point
                } catch let error as CKError where error.code == .serverRecordChanged {
                    pending.append(row)
                }
            }
            if pending.isEmpty { return result }
        }
        throw ICloudStatisticsError.unavailable
    }
}

@MainActor @Observable final class ICloudVideoPositions {
    private static let accountKey = "privateVideoPositions.account"
    private let defaults: UserDefaults?
    private let makeCloud: () -> any VideoPositionCloud
    private(set) var enabled: Bool
    private(set) var message = ""
    private(set) var working = false
    @ObservationIgnored private var accountObservation: AnyCancellable?
    @ObservationIgnored private var jobs: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var repeatFlush = Set<String>()
    @ObservationIgnored private var acknowledged: [String: VideoProgress] = [:]
    @ObservationIgnored private var generation = 0

    /// Only the shared library opts into a real settings store. Isolated test
    /// libraries never inherit the reader's iCloud choices or contact Apple.
    init(defaults: UserDefaults? = nil, makeCloud: @escaping () -> any VideoPositionCloud = { ICloudStatisticsDatabase() }) {
        self.defaults = defaults
        self.makeCloud = makeCloud
        enabled = defaults?.string(forKey: Self.accountKey) != nil
        if defaults != nil {
            accountObservation = NotificationCenter.default.publisher(for: .CKAccountChanged)
                .receive(on: DispatchQueue.main).sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.accountChanged() }
                }
        }
    }

    private func accountChanged() {
        guard enabled else { return }
        disable()
        message = "Your Apple Account changed. Turn sync on again to use this account."
    }

    func disable() {
        generation &+= 1
        for task in jobs.values { task.cancel() }
        jobs.removeAll()
        repeatFlush.removeAll()
        acknowledged.removeAll()
        defaults?.removeObject(forKey: Self.accountKey)
        enabled = false
        working = false
        message = ""
    }

    @discardableResult func enable(_ library: VideoLibraryStore) -> Task<Void, Never>? {
        guard defaults != nil, !enabled, !library.writesBlocked else { return nil }
        enabled = true
        return sync(library, authorize: true)
    }

    /// A full pass reads only locally present IDs. A pause or open touches one.
    /// Local library checkpoints are the durable retry queue after an offline edit.
    @discardableResult func sync(_ library: VideoLibraryStore, id: String? = nil, flush: Bool = false,
                                 authorize: Bool = false) -> Task<Void, Never>? {
        guard enabled, !library.writesBlocked, let defaults else { return nil }
        let book = library.progressSync.config?.account
        let key = (book ?? "") + "/" + (id ?? "*")
        if flush, let id {
            guard let point = library.positionForCloud(id, book: book), acknowledged[key] != point else { return nil }
        }
        if let task = jobs[key] {
            if flush { repeatFlush.insert(key) }
            return task
        }
        guard authorize || defaults.string(forKey: Self.accountKey) != nil else { return nil }
        let current = generation
        working = true
        let task = Task { @MainActor in
            defer {
                if current == generation {
                    jobs[key] = nil
                    working = !jobs.isEmpty
                    if repeatFlush.remove(key) != nil {
                        sync(library, id: id, flush: true)
                    }
                }
            }
            do {
                let cloud = makeCloud()
                let account = try await cloud.account()
                try Task.checkCancellation()
                guard current == generation else { return }
                if authorize { defaults.set(account, forKey: Self.accountKey) }
                guard defaults.string(forKey: Self.accountKey) == account else { throw ICloudStatisticsError.accountChanged }
                let ids = id.map { [$0] } ?? Array(Set(library.movies.map(\.id)))
                for offset in stride(from: 0, to: ids.count, by: 100) {
                    try Task.checkCancellation()
                    guard current == generation, library.progressSync.config?.account == book, !library.writesBlocked else { return }
                    let chunk = ids[offset..<min(ids.count, offset + 100)].filter { PodcastRules.validID($0) }
                    let rows = chunk.map {
                        VideoPositionQuery(id: $0, point: library.positionForCloud($0, book: book), account: account,
                                           book: book ?? library.progressJournal.owners[$0])
                    }
                    guard !rows.isEmpty else { continue }
                    let reply = try await cloud.exchangePositions(rows, account: account)
                    guard try await cloud.account() == account else { throw ICloudStatisticsError.accountChanged }
                    try Task.checkCancellation()
                    guard current == generation, library.progressSync.config?.account == book, !library.writesBlocked else { return }
                    var updates: [String: VideoProgress] = [:]
                    for (movie, row) in zip(chunk, rows) {
                        guard let point = reply[row.name], point.valid(),
                              VideoPositionQuery(id: movie, point: nil, account: account,
                                                 book: book ?? library.progressJournal.owners[movie]).name == row.name else { continue }
                        updates[movie] = point
                    }
                    try library.mergeCloudPositions(updates, book: book)
                    for (movie, point) in updates { acknowledged[(book ?? "") + "/" + movie] = point }
                }
                message = "Last synced " + Date.now.formatted(date: .abbreviated, time: .shortened)
            } catch {
                guard current == generation, !Task.isCancelled else { return }
                if (error as? ICloudStatisticsError) == .accountChanged { accountChanged(); return }
                if defaults.string(forKey: Self.accountKey) == nil { enabled = false }
                message = (error as? ICloudStatisticsError) == .signedOut
                    ? "Sign in to iCloud in Settings to sync positions."
                    : "Couldn’t sync with iCloud. Your local positions are safe. Try again later."
            }
        }
        jobs[key] = task
        return task
    }
}
