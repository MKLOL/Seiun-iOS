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
    /// CloudKit rejects individual CKAssets above 250 MB; fail early before uploading.
    static let maximumAssetBytes: Int64 = 250 * 1024 * 1024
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

    static func translated(_ error: Error) -> Error {
        if error is CancellationError || error is RecordingBackupError { return error }
        guard let error = error as? CKError else { return RecordingBackupError.unavailable }
        switch error.code {
        case .partialFailure:
            if let partial = error.partialErrorsByItemID?.values {
                // Prioritize actionable per-item failures (cancellation, auth, size, quota, missing)
                // over generic unavailable errors when CloudKit wraps record errors in partialFailure.
                var fallback: Error?
                for inner in partial {
                    let mapped = translated(inner)
                    if mapped is CancellationError { return mapped }
                    if let backup = mapped as? RecordingBackupError, backup != .unavailable { return backup }
                    fallback = fallback ?? mapped
                }
                return fallback ?? RecordingBackupError.unavailable
            }
            return RecordingBackupError.unavailable
        case .operationCancelled: return CancellationError()
        case .notAuthenticated: return RecordingBackupError.signedOut
        case .quotaExceeded: return RecordingBackupError.storageFull
        case .limitExceeded: return RecordingBackupError.tooLarge
        case .unknownItem: return RecordingBackupError.missing
        case .serverRecordChanged: return RecordingBackupError.changed
        default: return RecordingBackupError.unavailable
        }
    }

    static func entry(_ record: CKRecord) -> RecordingBackupEntry? {
        guard record.recordType == type, let title = record["title"] as? String, let addedAt = record["addedAt"] as? Date,
              let duration = record["durationSeconds"] as? Double, let fileExtension = record["fileExtension"] as? String else { return nil }
        let meta = RecordingBackupMeta(id: record.recordID.recordName, title: title, addedAt: addedAt,
                                       durationSeconds: duration, fileExtension: fileExtension)
        guard meta.isUsable else { return nil }
        let hash = record["transcriptHash"] as? String
        return RecordingBackupEntry(meta: meta, audioBytes: (record["audioBytes"] as? Int64) ?? 0,
                                    transcriptHash: hash?.isEmpty == false ? hash : nil, revision: record.recordChangeTag)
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
        guard size <= Self.maximumAssetBytes else { throw RecordingBackupError.tooLarge }
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("recording-backup-" + UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: staged) }
        do {
            try await prepareZone()
            let id = CKRecord.ID(recordName: upload.meta.id, zoneID: Self.zoneID)
            // Fetch only metadata fields so updating a title or transcript never downloads the audio asset.
            var isNewRecord = false
            let record: CKRecord
            if let fetched = try await database.records(for: [id], desiredKeys: ["title", "audioBytes", "fileExtension", "transcriptHash"])[id] {
                do { record = try fetched.get() }
                catch let error as CKError where error.code == .unknownItem {
                    record = CKRecord(recordType: Self.type, recordID: id)
                    isNewRecord = true
                }
            } else {
                record = CKRecord(recordType: Self.type, recordID: id)
                isNewRecord = true
            }
            if !isNewRecord {
                try upload.checkRemoteTitle(record["title"] as? String, replacing: existing)
            }
            let existingExtension = record["fileExtension"] as? String
            record["title"] = upload.meta.title
            record["addedAt"] = upload.meta.addedAt
            record["durationSeconds"] = upload.meta.durationSeconds
            record["fileExtension"] = upload.meta.fileExtension
            if isNewRecord || (record["audioBytes"] as? Int64) != size || existingExtension != upload.meta.fileExtension {
                record["audio"] = CKAsset(fileURL: upload.audio)
                record["audioBytes"] = size
            }
            if let transcript = upload.transcript {
                let hash = RecordingBackupCoding.hash(transcript)
                let current = record["transcriptHash"] as? String
                if isNewRecord || current != hash {
                    if let current, !current.isEmpty, existing?.transcriptHash != current {
                        throw RecordingBackupError.changed
                    }
                    try transcript.write(to: staged, options: .atomic)
                    record["transcript"] = CKAsset(fileURL: staged)
                    record["transcriptHash"] = hash
                }
            } else if !isNewRecord, let current = record["transcriptHash"] as? String, !current.isEmpty {
                guard existing?.transcriptHash == current else { throw RecordingBackupError.changed }
                record["transcript"] = nil
                record["transcriptHash"] = nil
            }
            try await saveRecord(record, progress: progress)
            progress(1)
        } catch { throw Self.translated(error) }
    }

    func download(_ entry: RecordingBackupEntry, audioTo destination: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> Data? {
        try await requireAccount()
        do {
            let record = try await fetchRecord(CKRecord.ID(recordName: entry.id, zoneID: Self.zoneID), progress: progress)
            try Task.checkCancellation()
            guard let audio = (record["audio"] as? CKAsset)?.fileURL else { throw RecordingBackupError.invalid }
            let transcript = try Self.checkedTranscript(record["transcript"] as? CKAsset, expected: entry.transcriptHash)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: audio, to: destination)
            progress(1)
            return transcript
        } catch { throw Self.translated(error) }
    }

    /// The reader selected the listed copy. Another device can change it before the asset arrives.
    static func checkedTranscript(_ asset: CKAsset?, expected: String?) throws -> Data? {
        guard let asset else {
            guard expected == nil else { throw RecordingBackupError.changed }
            return nil
        }
        guard let expected else { throw RecordingBackupError.changed }
        guard let file = asset.fileURL, let data = try? Data(contentsOf: file) else {
            throw RecordingBackupError.unreadableTranscript
        }
        guard RecordingBackupCoding.hash(data) == expected else { throw RecordingBackupError.changed }
        return data
    }

    private func saveRecord(_ record: CKRecord, progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        let operation = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: nil)
        operation.configuration.qualityOfService = .userInitiated
        operation.configuration.allowsCellularAccess = true
        // Also guard against an edit made after the metadata fetch.
        operation.savePolicy = .ifServerRecordUnchanged
        operation.isAtomic = true
        operation.perRecordProgressBlock = { _, fraction in
            if fraction.isFinite { progress(min(1, max(0, fraction))) }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let state = OperationState<Void>()
                operation.perRecordSaveBlock = { _, result in
                    if case .failure(let error) = result { state.setError(error) }
                }
                operation.modifyRecordsResultBlock = { result in
                    if let recordError = state.takeError() {
                        state.resume(continuation, with: .failure(recordError))
                    } else {
                        state.resume(continuation, with: result)
                    }
                }
                database.add(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    private func fetchRecord(_ id: CKRecord.ID, progress: @escaping @Sendable (Double) -> Void) async throws -> CKRecord {
        try Task.checkCancellation()
        let operation = CKFetchRecordsOperation(recordIDs: [id])
        operation.configuration.qualityOfService = .userInitiated
        operation.configuration.allowsCellularAccess = true
        operation.perRecordProgressBlock = { _, fraction in
            if fraction.isFinite { progress(min(1, max(0, fraction))) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CKRecord, Error>) in
                let state = OperationState<CKRecord>()
                operation.perRecordResultBlock = { _, result in
                    state.setResult(result)
                }
                operation.fetchRecordsResultBlock = { result in
                    if let perRecord = state.takeResult() {
                        state.resume(continuation, with: perRecord)
                    } else if case .failure(let error) = result {
                        state.resume(continuation, with: .failure(error))
                    } else {
                        state.resume(continuation, with: .failure(RecordingBackupError.missing))
                    }
                }
                database.add(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    func transcript(_ entry: RecordingBackupEntry) async throws -> Data? {
        try await requireAccount()
        do {
            let id = CKRecord.ID(recordName: entry.id, zoneID: Self.zoneID)
            // Asking for one field keeps the audio asset from being downloaded with it.
            guard let result = try await database.records(for: [id], desiredKeys: ["transcript"])[id] else { throw RecordingBackupError.missing }
            return try Self.checkedTranscript(result.get()["transcript"] as? CKAsset, expected: entry.transcriptHash)
        } catch { throw Self.translated(error) }
    }

    func delete(_ entry: RecordingBackupEntry) async throws {
        guard PodcastRules.validID(entry.id) else { throw RecordingBackupError.invalid }
        try await requireAccount()
        let id = CKRecord.ID(recordName: entry.id, zoneID: Self.zoneID)
        do {
            // Validate the reviewed version immediately before deletion without
            // downloading the reader's audio or transcript assets.
            guard let result = try await database.records(for: [id], desiredKeys: Self.listedKeys)[id] else {
                throw RecordingBackupError.unavailable
            }
            try entry.checkReviewedCopy(Self.entry(try result.get()))
            try Task.checkCancellation()
            _ = try await database.deleteRecord(withID: id)
        }
        catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound { return }
        catch { throw Self.translated(error) }
    }
}

/// Coordinates per-record and overall CloudKit operation callbacks so a continuation resumes once.
nonisolated private final class OperationState<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private var recordError: Error?
    private var recordResult: Result<Value, Error>?

    func setError(_ error: Error) {
        lock.withLock { if recordError == nil { recordError = error } }
    }
    func takeError() -> Error? { lock.withLock { recordError } }
    func setResult(_ result: Result<Value, Error>) { lock.withLock { recordResult = result } }
    func takeResult() -> Result<Value, Error>? { lock.withLock { recordResult } }
    func resume(_ continuation: CheckedContinuation<Value, Error>, with result: Result<Value, Error>) {
        let shouldResume = lock.withLock {
            guard !resumed else { return false }
            resumed = true
            return true
        }
        guard shouldResume else { return }
        continuation.resume(with: result)
    }
}
