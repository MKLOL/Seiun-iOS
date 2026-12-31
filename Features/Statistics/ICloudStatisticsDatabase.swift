import CloudKit
import Foundation

/// The zone change token and its complete projection are checkpointed together. Writes always
/// carry the fetched record's change tag so concurrent saves can be merged on the next attempt.
nonisolated struct ICloudStatisticsCache: Codable, Sendable {
    var days: [String: ICloudStatisticsDay] = [:]
    var token: Data?

    private static func file(account: String) throws -> URL {
        let url = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var dir = url.appendingPathComponent("PrivateReadingStatistics", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try dir.setResourceValues(flags)
        return dir.appendingPathComponent(account + ".json")
    }

    @concurrent static func load(account: String) async throws -> Self {
        let file = try file(account: account)
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        // The server is authoritative for this derived cache. A damaged cache restarts the zone scan.
        return (try? JSONDecoder().decode(Self.self, from: Data(contentsOf: file))) ?? Self()
    }

    @concurrent func persist(account: String) async throws {
        try Task.checkCancellation()
        try JSONEncoder().encode(self).write(to: Self.file(account: account), options: .atomic)
    }
}

nonisolated protocol ICloudStatisticsTransport: Sendable {
    func account() async throws -> String
    func prepareZone() async throws
    func pull(_ old: ICloudStatisticsCache) async throws -> ICloudStatisticsCache
    func push(_ local: [ICloudStatisticsDay], cached: ICloudStatisticsCache, account expectedAccount: String) async throws -> Bool
}

nonisolated struct ICloudStatisticsDatabase: ICloudStatisticsTransport {
    static let containerID = "iCloud.com.ristache.seiun"
    static let type = "ReadingStatisticsDay"
    static let zoneID = CKRecordZone.ID(zoneName: "ReadingStatistics", ownerName: CKCurrentUserDefaultName)
    let container = CKContainer(identifier: containerID)
    private var database: CKDatabase { container.privateCloudDatabase }

    private func withConfiguredDatabase<T>(_ body: @Sendable (CKDatabase) async throws -> T) async throws -> T {
        let config = CKOperation.Configuration()
        config.qualityOfService = .userInitiated
        config.allowsCellularAccess = true
        return try await database.configuredWith(configuration: config, body: body)
    }

    func account() async throws -> String {
        switch try await container.accountStatus() {
        case .available: break
        case .noAccount, .restricted: throw ICloudStatisticsError.signedOut
        default: throw ICloudStatisticsError.unavailable
        }
        return ICloudStatisticsDay.bookKey(try await container.userRecordID().recordName)
    }

    func prepareZone() async throws {
        try await withConfiguredDatabase { db in
            do { _ = try await db.recordZone(for: Self.zoneID) }
            catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
                _ = try await db.save(CKRecordZone(zoneID: Self.zoneID))
            }
        }
    }

    private func day(_ record: CKRecord) throws -> ICloudStatisticsDay {
        guard record.recordType == Self.type, let data = record["payload"] as? Data else {
            throw ICloudStatisticsError.invalidData
        }
        return try ICloudStatisticsDay.decode(data, key: record.recordID.recordName)
    }

    func pull(_ old: ICloudStatisticsCache) async throws -> ICloudStatisticsCache {
        var cache = old
        var token = try? old.token.flatMap { try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
        if token == nil { cache = ICloudStatisticsCache() }
        var recreatedZone = false
        while true {
            try Task.checkCancellation()
            do {
                let currentToken = token
                let changes = try await withConfiguredDatabase { db in
                    try await db.recordZoneChanges(inZoneWith: Self.zoneID, since: currentToken, resultsLimit: 200)
                }
                for (id, result) in changes.modificationResultsByID {
                    let record = try result.get().record
                    if record.recordType == Self.type { cache.days[id.recordName] = try day(record) }
                }
                for deletion in changes.deletions { cache.days[deletion.recordID.recordName] = nil }
                token = changes.changeToken
                if !changes.moreComing {
                    cache.token = try NSKeyedArchiver.archivedData(withRootObject: changes.changeToken, requiringSecureCoding: true)
                    return cache
                }
            } catch let error as CKError where error.code == .changeTokenExpired && token != nil {
                cache = ICloudStatisticsCache()
                token = nil
            } catch let error as CKError where (error.code == .zoneNotFound || error.code == .userDeletedZone) && !recreatedZone {
                recreatedZone = true
                cache = ICloudStatisticsCache()
                token = nil
                try await prepareZone()
            }
        }
    }

    func push(_ local: [ICloudStatisticsDay], cached: ICloudStatisticsCache, account expectedAccount: String) async throws -> Bool {
        var savedChanges = false
        let pending = try ICloudStatisticsDay.uploads(local, matching: cached.days).filter { day in
            guard let remote = cached.days[day.key] else { return true }
            return remote.merging(day) != remote
        }
        for start in stride(from: 0, to: pending.count, by: 50) {
            try Task.checkCancellation()
            let chunk = Array(pending[start..<min(start + 50, pending.count)])
            if try await pushBatch(chunk, account: expectedAccount, attempt: 0) {
                savedChanges = true
            }
        }
        return savedChanges
    }

    private func pushBatch(_ rows: [ICloudStatisticsDay], account expectedAccount: String, attempt: Int) async throws -> Bool {
        guard !rows.isEmpty else { return false }
        try Task.checkCancellation()
        let ids = rows.map { CKRecord.ID(recordName: $0.key, zoneID: Self.zoneID) }
        let fetched: [CKRecord.ID: Result<CKRecord, any Error>]
        do {
            fetched = try await withConfiguredDatabase { db in
                try await db.records(for: ids)
            }
        } catch let error as CKError where error.code == .limitExceeded && rows.count > 1 {
            let mid = rows.count / 2
            let left = try await pushBatch(Array(rows[..<mid]), account: expectedAccount, attempt: attempt)
            let right = try await pushBatch(Array(rows[mid...]), account: expectedAccount, attempt: attempt)
            return left || right
        }

        var savedChanges = false
        var updates: [(row: ICloudStatisticsDay, record: CKRecord)] = []
        for (row, id) in zip(rows, ids) {
            guard let result = fetched[id] else { throw ICloudStatisticsError.invalidData }
            let record: CKRecord
            var merged = row
            switch result {
            case .success(let fetchedRecord):
                record = fetchedRecord
                let remote = try day(record)
                if remote.manga != row.manga {
                    // Another device claimed the primary key after our last pull.
                    if try await pushBatch([row.alternateEdition()], account: expectedAccount, attempt: attempt) {
                        savedChanges = true
                    }
                    continue
                }
                guard remote.group == row.group else { throw ICloudStatisticsError.invalidData }
                merged = remote.merging(row)
                if merged == remote { continue }
            case .failure(let error):
                guard (error as? CKError)?.code == .unknownItem else { throw error }
                record = CKRecord(recordType: Self.type, recordID: id)
            }
            record["payload"] = try JSONEncoder().encode(merged) as NSData
            updates.append((row, record))
        }
        guard !updates.isEmpty else { return savedChanges }
        guard try await account() == expectedAccount else { throw ICloudStatisticsError.accountChanged }
        try Task.checkCancellation()

        let recordsToSave = updates.map(\.record)
        let saved: (saveResults: [CKRecord.ID: Result<CKRecord, any Error>], deleteResults: [CKRecord.ID: Result<Void, any Error>])
        do {
            saved = try await withConfiguredDatabase { db in
                try await db.modifyRecords(saving: recordsToSave, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
            }
        } catch let error as CKError where error.code == .limitExceeded && updates.count > 1 {
            let subset = updates.map(\.row)
            let mid = subset.count / 2
            let left = try await pushBatch(Array(subset[..<mid]), account: expectedAccount, attempt: attempt)
            let right = try await pushBatch(Array(subset[mid...]), account: expectedAccount, attempt: attempt)
            return savedChanges || left || right
        }

        var conflictedRows: [ICloudStatisticsDay] = []
        var firstConflictError: Error?
        for (row, record) in updates {
            guard let result = saved.saveResults[record.recordID] else { throw ICloudStatisticsError.invalidData }
            do {
                _ = try result.get()
                savedChanges = true
            } catch let error as CKError where error.code == .serverRecordChanged {
                conflictedRows.append(row)
                if firstConflictError == nil { firstConflictError = error }
            }
        }
        if !conflictedRows.isEmpty {
            guard attempt < 3 else { throw firstConflictError ?? ICloudStatisticsError.unavailable }
            let retried = try await pushBatch(conflictedRows, account: expectedAccount, attempt: attempt + 1)
            savedChanges = savedChanges || retried
        }
        return savedChanges
    }
}
