import CloudKit
import Foundation

/// Keeps recordings in the reader's own private iCloud database, for readers without a library
/// account. It uses the app's existing CloudKit container and counts against the reader's
/// iCloud storage.
///
/// One `PodcastRecording` record per recording, named by its id, in the `PodcastRecordings`
/// zone: `title`, `addedAt`, `durationSeconds`, `fileExtension`, `audioBytes`,
/// `transcriptHash`, and the `audio` and `transcript` assets. The record type has to be
/// deployed to the production schema before a TestFlight or App Store build can save it.
nonisolated struct ICloudRecordingBackup: RecordingBackupStore {
    static let type = "PodcastRecording"
    static let zoneID = CKRecordZone.ID(zoneName: "PodcastRecordings", ownerName: CKCurrentUserDefaultName)
    /// Everything except the two assets, so listing never downloads audio.
    private static let listedKeys = ["title", "addedAt", "durationSeconds", "fileExtension", "audioBytes", "transcriptHash"]

    let container = CKContainer(identifier: ICloudStatisticsDatabase.containerID)
    private var database: CKDatabase { container.privateCloudDatabase }

    private func requireAccount() async throws {
        do {
            switch try await container.accountStatus() {
            case .available: return
            case .noAccount, .restricted: throw RecordingBackupError.signedOut
            default: throw RecordingBackupError.unavailable
            }
        } catch let error as RecordingBackupError { throw error }
        catch { throw Self.translated(error) }
    }

    private func prepareZone() async throws {
        do { _ = try await database.recordZone(for: Self.zoneID) }
        catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            _ = try await database.save(CKRecordZone(zoneID: Self.zoneID))
        }
    }

    private static func translated(_ error: Error) -> Error {
        if error is CancellationError || error is RecordingBackupError { return error }
        guard let error = error as? CKError else { return RecordingBackupError.unavailable }
        switch error.code {
        case .notAuthenticated: return RecordingBackupError.signedOut
        case .quotaExceeded: return RecordingBackupError.storageFull
        case .unknownItem: return RecordingBackupError.missing
        default: return RecordingBackupError.unavailable
        }
    }

    private static func entry(_ record: CKRecord) -> RecordingBackupEntry? {
        guard record.recordType == type, let title = record["title"] as? String, let addedAt = record["addedAt"] as? Date,
              let duration = record["durationSeconds"] as? Double, let fileExtension = record["fileExtension"] as? String else { return nil }
        let meta = RecordingBackupMeta(id: record.recordID.recordName, title: title, addedAt: addedAt,
                                       durationSeconds: duration, fileExtension: fileExtension)
        guard meta.isUsable else { return nil }
        let hash = record["transcriptHash"] as? String
        return RecordingBackupEntry(meta: meta, audioBytes: (record["audioBytes"] as? Int64) ?? 0,
                                    transcriptHash: hash?.isEmpty == false ? hash : nil)
    }

    func list() async throws -> [RecordingBackupEntry] {
        try await requireAccount()
        do {
            var entries: [String: RecordingBackupEntry] = [:]
            var token: CKServerChangeToken?
            while true {
                try Task.checkCancellation()
                let changes: (modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, Error>],
                              deletions: [CKDatabase.RecordZoneChange.Deletion], changeToken: CKServerChangeToken, moreComing: Bool)
                do {
                    changes = try await database.recordZoneChanges(inZoneWith: Self.zoneID, since: token, desiredKeys: Self.listedKeys, resultsLimit: 200)
                } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
                    return [] // Nothing has been backed up from any device yet.
                }
                for (id, result) in changes.modificationResultsByID {
                    if let record = try? result.get().record, let entry = Self.entry(record) { entries[id.recordName] = entry }
                }
                for deletion in changes.deletions { entries[deletion.recordID.recordName] = nil }
                token = changes.changeToken
                if !changes.moreComing { break }
            }
            return entries.values.sorted { $0.meta.addedAt > $1.meta.addedAt }
        } catch { throw Self.translated(error) }
    }

    func upload(_ upload: RecordingBackupUpload, replacing existing: RecordingBackupEntry?,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        guard upload.meta.isUsable else { throw RecordingBackupError.invalid }
        try await requireAccount()
        let size = (try? upload.audio.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size > 0 else { throw RecordingBackupError.invalid }
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("recording-backup-" + UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: staged) }
        do {
            try await prepareZone()
            let id = CKRecord.ID(recordName: upload.meta.id, zoneID: Self.zoneID)
            // Changing an existing record keeps its audio asset; only the changed fields are sent.
            let record: CKRecord
            do { record = try await database.record(for: id) }
            catch let error as CKError where error.code == .unknownItem { record = CKRecord(recordType: Self.type, recordID: id) }
            record["title"] = upload.meta.title
            record["addedAt"] = upload.meta.addedAt
            record["durationSeconds"] = upload.meta.durationSeconds
            record["fileExtension"] = upload.meta.fileExtension
            if record["audio"] == nil || (record["audioBytes"] as? Int64) != size {
                record["audio"] = CKAsset(fileURL: upload.audio)
                record["audioBytes"] = size
            }
            if let transcript = upload.transcript {
                let hash = RecordingBackupCoding.hash(transcript)
                if (record["transcriptHash"] as? String) != hash || record["transcript"] == nil {
                    try transcript.write(to: staged, options: .atomic)
                    record["transcript"] = CKAsset(fileURL: staged)
                    record["transcriptHash"] = hash
                }
            } else {
                record["transcript"] = nil
                record["transcriptHash"] = nil
            }
            let saved = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys, atomically: true)
            guard let result = saved.saveResults[id] else { throw RecordingBackupError.unavailable }
            _ = try result.get()
            progress(1)
        } catch { throw Self.translated(error) }
    }

    func download(_ entry: RecordingBackupEntry, audioTo destination: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> Data? {
        try await requireAccount()
        do {
            let record = try await database.record(for: CKRecord.ID(recordName: entry.id, zoneID: Self.zoneID))
            guard let audio = (record["audio"] as? CKAsset)?.fileURL else { throw RecordingBackupError.invalid }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: audio, to: destination)
            progress(1)
            guard let transcript = (record["transcript"] as? CKAsset)?.fileURL else { return nil }
            return try? Data(contentsOf: transcript)
        } catch { throw Self.translated(error) }
    }

    func transcript(_ entry: RecordingBackupEntry) async throws -> Data? {
        try await requireAccount()
        do {
            let id = CKRecord.ID(recordName: entry.id, zoneID: Self.zoneID)
            // Asking for one field keeps the audio asset from being downloaded with it.
            guard let result = try await database.records(for: [id], desiredKeys: ["transcript"])[id] else { throw RecordingBackupError.missing }
            guard let file = (try result.get()["transcript"] as? CKAsset)?.fileURL else { return nil }
            return try? Data(contentsOf: file)
        } catch { throw Self.translated(error) }
    }

    func delete(_ id: String) async throws {
        guard PodcastRules.validID(id) else { return }
        try await requireAccount()
        do { _ = try await database.deleteRecord(withID: CKRecord.ID(recordName: id, zoneID: Self.zoneID)) }
        catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound { return }
        catch { throw Self.translated(error) }
    }
}
