// SPDX-License-Identifier: GPL-3.0-or-later
import Compression
import ViewerCore
import Foundation
import UIKit

/// One bounded record per medium, regardless of the number of plays or devices.
/// This key is excluded from full book reconciliation. Only a device's own
/// counters enter its upload, never values read from another provider.
nonisolated enum MediaTotalsExchange {
    static let limit = 900_000
    static func key(_ kind: MediaStudyKind) -> String { "sync/maps/media/v1/\(kind.rawValue).zlib" }

    static func pack(_ snapshot: MediaStatisticsSnapshot) throws -> Data {
        let input = try snapshot.encoded()
        var bytes = Data(count: limit)
        let length = bytes.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { raw in
                compression_encode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, limit,
                                          raw.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard length > 0 else { throw ICloudStatisticsError.invalidData }
        bytes.count = length
        return bytes
    }

    static func unpack(_ input: Data) throws -> MediaStatisticsSnapshot {
        guard !input.isEmpty, input.count <= limit else { throw ICloudStatisticsError.invalidData }
        var bytes = Data(count: limit + 1)
        let length = bytes.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { raw in
                compression_decode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, limit + 1,
                                          raw.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard length > 0, length <= limit else { throw ICloudStatisticsError.invalidData }
        bytes.count = length
        return try MediaStatisticsSnapshot.decode(bytes)
    }

    /// Retry compare-and-swap races, including simultaneous first publication.
    @concurrent static func exchange(_ local: MediaStatisticsSnapshot, kind: MediaStudyKind,
                                     via client: any HttpSyncKvTransport) async throws -> MediaStatisticsSnapshot {
        let key = key(kind)
        for attempt in 0...3 {
            try Task.checkCancellation()
            let fetched = try await client.getBounded(key: key, maxBytes: limit)
            let old = try fetched.map { try unpack($0.body) } ?? .init()
            var next = old
            next.include(local)
            if next == old { return old }
            let condition = try fetched.map { try HttpSyncKvWriteCondition.matching($0.etag) } ?? .absent
            let body = try pack(next)
            try Task.checkCancellation()
            do {
                let reply = try await client.put(key: key, contentType: "application/octet-stream", body: body, condition: condition)
                guard reply.key == key, reply.size == body.count, reply.etag == "sha256:" + ContentHash.data(body)
                else { throw ICloudStatisticsError.invalidData }
                return next
            } catch let error as HttpSyncError where error.statusCode == 412 && attempt < 3 { continue }
        }
        throw ICloudStatisticsError.unavailable
    }
}

/// Staff events have a separate write-only service. Never treat a successful
/// ordinary sync, a library name, or an old cached role as upload permission.
nonisolated struct MediaStaffService: Sendable {
    enum Failure: Error { case denied, invalidReply }
    var send: BookSyncBugReport.Transport = BookSyncBugReport.upload

    private func request(_ config: HttpSyncConfig, path: String, bytes: Data? = nil) async throws -> Data {
        guard BookSyncBugReport.canSend(using: config), let url = URL(string: config.baseURL + "/v1/media-interactions/" + path)
        else { throw Failure.denied }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        if let bytes {
            request.httpMethod = "PUT"
            request.httpBody = bytes
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        try Task.checkCancellation()
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse, http.url == url else { throw Failure.invalidReply }
        if [401, 403].contains(http.statusCode) { throw Failure.denied }
        guard http.statusCode == 200, data.count <= 4096 else { throw Failure.invalidReply }
        return data
    }

    func verify(_ config: HttpSyncConfig) async throws {
        struct Permission: Decodable { var enabled: Bool; var version: Int; var maxBytes: Int }
        let data = try await request(config, path: "capabilities")
        let permission = try JSONDecoder().decode(Permission.self, from: data)
        guard permission.enabled, permission.version == 1, permission.maxBytes >= 131072 else { throw Failure.denied }
    }

    func upload(_ batch: MediaInteractionBatch, kind: MediaStudyKind, config: HttpSyncConfig) async throws {
        struct Receipt: Decodable { var id: String; var stored: Bool }
        guard (1...131072).contains(batch.data.count), batch.id == ContentHash.data(batch.data)
        else { throw Failure.invalidReply }
        let reply = try await request(config, path: kind.rawValue + "/" + batch.id, bytes: batch.data)
        let receipt = try JSONDecoder().decode(Receipt.self, from: reply)
        guard receipt.stored, receipt.id == batch.id else { throw Failure.invalidReply }
    }
}

@Observable @MainActor final class BookSyncMediaStatistics {
    private let kind: MediaStudyKind
    private let defaults: UserDefaults
    private let connection: () -> HttpSyncConfig
    private let transport: (HttpSyncConfig) -> any HttpSyncKvTransport
    private let staff: MediaStaffService
    private let vendor: String?
    @ObservationIgnored weak var study: MediaStudy?
    @ObservationIgnored private var delayed: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var eventsPending = false
    private(set) var enrolling = false
    private(set) var working = false
    private(set) var enabled = false
    private(set) var snapshot = MediaStatisticsSnapshot()
    private(set) var message = ""
    private(set) var staffAvailable = false
    private(set) var sharing = false
    private(set) var staffMessage = ""
    private var prefix: String { Self.prefix(kind) }
    private static func prefix(_ kind: MediaStudyKind) -> String { "bookMedia.v1." + kind.rawValue + "." }
    private static let reset = Notification.Name("SeiunMediaLibraryChanged")
    private var currentScope: String? { defaults.string(forKey: prefix + "scope") }

    init(kind: MediaStudyKind, defaults: UserDefaults,
         connection: @escaping () -> HttpSyncConfig = { HttpSyncSettingsStore.shared.currentConfig() },
         transport: @escaping (HttpSyncConfig) -> any HttpSyncKvTransport = {
             HttpSyncKvClient(baseURL: $0.baseURL, bearerToken: $0.token)
         }, staff: MediaStaffService = .init(), vendor: String? = UIDevice.current.identifierForVendor?.uuidString) {
        self.kind = kind
        self.defaults = defaults
        self.connection = connection
        self.transport = transport
        self.staff = staff
        self.vendor = vendor
        enabled = defaults.string(forKey: Self.prefix(kind) + "account") != nil
        sharing = defaults.string(forKey: Self.prefix(kind) + "scope") != nil
        if sharing && (vendor == nil || defaults.string(forKey: prefix + "vendor") != vendor) { forgetStaff() }
        NotificationCenter.default.addObserver(self, selector: #selector(resetLibrary), name: Self.reset, object: defaults)
        NotificationCenter.default.addObserver(self, selector: #selector(foreground), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    /// Clear both preferences even if a medium hasn't been opened in this process.
    static func disconnect(_ defaults: UserDefaults) {
        NotificationCenter.default.post(name: reset, object: defaults)
        for kind in [MediaStudyKind.video, .podcast] {
            for key in ["account", "scope", "staffAccount", "vendor"] {
                defaults.removeObject(forKey: prefix(kind) + key)
            }
        }
    }

    @objc private func resetLibrary() {
        cancel()
        enabled = false
        forgetStaff()
        staffAvailable = false
        message = ""
        staffMessage = ""
        publish(.init())
    }

    @objc private func foreground() { flushPending() }

    func flushPending() {
        if dirty || eventsPending { synchronize() }
    }

    private func publish(_ value: MediaStatisticsSnapshot) {
        if snapshot != value { snapshot = value; study?.invalidateProjection() }
    }

    private func cancel() {
        generation &+= 1
        running?.cancel()
        running = nil
        delayed?.cancel()
        delayed = nil
        working = false
        enrolling = false
        dirty = false
        eventsPending = false
    }

    private func forgetStaff() {
        if let scope = currentScope, let history = study?.episodes {
            Task { try? await history.endInteractionUpload(scope: scope) }
        }
        sharing = false
        eventsPending = false
        staffMessage = ""
        for key in ["scope", "staffAccount", "vendor"] { defaults.removeObject(forKey: prefix + key) }
    }

    func setEnabled(_ value: Bool) {
        let config = connection()
        guard !value || config.isConfigured else { return }
        cancel()
        enabled = value
        message = ""
        defaults.set(value ? config.account : nil, forKey: prefix + "account")
        if !value { publish(.init()) }
        synchronize()
    }

    /// Only the statistics view probes for the optional staff control.
    func checkAccess() async {
        let config = connection(), stamp = generation
        guard config.isConfigured else { staffAvailable = false; return }
        do {
            try await staff.verify(config)
            guard generation == stamp, connection() == config, !Task.isCancelled else { return }
            staffAvailable = true
        } catch {
            guard generation == stamp, connection() == config, !Task.isCancelled else { return }
            staffAvailable = false
            if case MediaStaffService.Failure.denied = error { setSharing(false) }
        }
    }

    @discardableResult func setSharing(_ value: Bool) -> Task<Void, Never>? {
        let config = connection()
        guard value else {
            guard sharing || enrolling else { return nil }
            cancel()
            forgetStaff()
            return enabled ? synchronize() : nil
        }
        guard staffAvailable, !sharing, !enrolling, config.isConfigured, let vendor, let study, study.episodes.enabled else { return nil }
        cancel()
        let stamp = generation, scope = UUID().uuidString
        working = true
        enrolling = true
        running = Task {
            defer {
                if generation == stamp { enrolling = false; running = nil; working = false; if enabled { synchronize() } }
            }
            do {
                try await staff.verify(config)
                guard stamp == generation, connection() == config, !Task.isCancelled, study.episodes.enabled else { return }
                // Flush and skip existing local history before recording consent.
                try await study.episodes.beginInteractionUpload(scope: scope)
                guard stamp == generation, connection() == config, !Task.isCancelled, study.episodes.enabled else {
                    try? await study.episodes.endInteractionUpload(scope: scope)
                    return
                }
                defaults.set(config.account, forKey: prefix + "staffAccount")
                defaults.set(vendor, forKey: prefix + "vendor")
                defaults.set(scope, forKey: prefix + "scope")
                sharing = true
                staffMessage = "Sharing new interactions only."
            } catch {
                if stamp == generation { staffMessage = "Couldn’t enable sharing. Check your connection and staff access." }
            }
        }
        return running
    }

    /// Coalesce playback checkpoints. No extra timer when idle.
    func changed(flush: Bool, events: Bool = false) {
        if events && sharing { eventsPending = true }
        if !events && enabled { dirty = true }
        guard dirty || eventsPending else { return }
        if flush && running == nil { synchronize(); return }
        schedulePending()
    }

    private func schedulePending() {
        guard delayed == nil, dirty || eventsPending else { return }
        delayed = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self else { return }
            self.delayed = nil
            if self.running == nil { self.flushPending() }
            else { self.schedulePending() }
        }
    }

    @discardableResult func synchronize() -> Task<Void, Never>? {
        guard enabled || sharing, running == nil, let study, study.canEditGoal else { return running }
        let config = connection()
        guard config.isConfigured else { return nil }
        guard (!enabled || defaults.string(forKey: prefix + "account") == config.account),
              (!sharing || defaults.string(forKey: prefix + "staffAccount") == config.account) else {
            Self.disconnect(defaults)
            return nil
        }
        delayed?.cancel()
        delayed = nil
        working = true
        let stamp = generation
        let local = study.cloud.contribution(study.localTotals)
        dirty = false
        eventsPending = false
        running = Task {
            @MainActor func active() -> Bool { stamp == generation && !Task.isCancelled && connection() == config }
            defer {
                if stamp == generation { running = nil; working = false }
            }
            if enabled {
                do {
                    let result = try await MediaTotalsExchange.exchange(local, kind: kind, via: transport(config))
                    guard active() else { return }
                    publish(result)
                    message = "Book Sync updated " + Date.now.formatted(date: .abbreviated, time: .shortened)
                } catch {
                    guard active() else { return }
                    dirty = true
                    message = "Book Sync couldn’t update totals. Local statistics are safe. Try again later."
                }
            }
            guard active(), sharing, let scope = currentScope, study.episodes.enabled else { return }
            do {
                try await staff.verify(config)
                guard active() else { return }
                staffAvailable = true
                try await study.episodes.beginInteractionUpload(scope: scope)
                // Bound the work on resume. Drain larger offline backlogs in later batches.
                for index in 0..<4 {
                    guard active(), study.episodes.enabled,
                          let batch = try await study.episodes.nextInteractionBatch(scope: scope) else { break }
                    guard active(), study.episodes.enabled else { return }
                    try await staff.upload(batch, kind: kind, config: config)
                    guard active() else { return }
                    try await study.episodes.acknowledgeInteractionBatch(batch, scope: scope)
                    if !batch.more { break }
                    if index == 3 { changed(flush: false, events: true) }
                }
                if active() { staffMessage = "Staff interactions updated." }
            } catch MediaStaffService.Failure.denied {
                if active() { forgetStaff(); staffAvailable = false }
            } catch {
                if active() { eventsPending = true; staffMessage = "Couldn’t send interactions. Will retry later." }
            }
        }
        return running
    }
}
