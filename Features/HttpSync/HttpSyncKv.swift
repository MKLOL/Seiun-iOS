//
//  HttpSyncKv.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation

// The app provides the Rust FFI entry point and the background session it reattaches on launch.
nonisolated extension HttpSyncKvClient {
    convenience init(
        baseURL: String,
        bearerToken: String,
        session: URLSession? = nil,
        multipartPartSizeBytes: Int64 = HttpSyncKvClient.maxMultipartPartSizeBytes,
        multipartThresholdBytes: Int64 = HttpSyncKvClient.defaultMultipartThresholdBytes,
        onTransfer: @escaping @Sendable (HttpSyncTransferSample) -> Void = { _ in }
    ) {
        self.init(baseURL: baseURL, bearerToken: bearerToken, core: HoshiCore.call, session: session,
                  background: { HttpSyncBackgroundDownloads.shared },
                  multipartPartSizeBytes: multipartPartSizeBytes, multipartThresholdBytes: multipartThresholdBytes,
                  onTransfer: onTransfer)
    }
}

/// Whether any other request would fail as well: there is no connection, or the server refused the token.
nonisolated func httpSyncIsCutOff(_ error: Error) -> Bool {
    NetworkReachability.isNetworkFailure(error) || (error as? HttpSyncError)?.statusCode == 401
}

/// Records the exact ETags produced by one full reconcile. Comparing the post-reconcile list to
/// this expected fingerprint distinguishes our own writes from a concurrent device write, so map
/// publication is safe without forcing an otherwise identical second full scan.
nonisolated final class HttpSyncWriteTrackingTransport: HttpSyncKvTransport, @unchecked Sendable {
    private enum Mutation {
        case put(key: String, etag: String?)
        case delete(key: String)
    }

    private let base: HttpSyncKvTransport
    private let lock = NSLock()
    private var mutations: [Mutation] = []
    private var cutOff = false
    /// True while the newest request failed in a way that the next one would too.
    var isCutOff: Bool { lock.withLock { cutOff } }

    init(base: HttpSyncKvTransport) {
        self.base = base
    }

    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        let response = try await noting { try await base.put(key: key, contentType: contentType, body: body) }
        record(.put(key: key, etag: response.etag))
        return response
    }

    func put(key: String, contentType: String, body: Data, condition: HttpSyncKvWriteCondition) async throws -> HttpSyncKvWriteResponse {
        let response = try await noting { try await base.put(key: key, contentType: contentType, body: body, condition: condition) }
        record(.put(key: key, etag: response.etag))
        return response
    }

    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        let response = try await noting { try await base.putFile(key: key, contentType: contentType, fileURL: fileURL) }
        record(.put(key: key, etag: response.etag))
        return response
    }

    func get(key: String) async throws -> HttpSyncKvFetched? {
        try await noting { try await base.get(key: key) }
    }

    func getBounded(key: String, maxBytes: Int) async throws -> HttpSyncKvFetched? {
        try await noting(raw: true) { try await base.getBounded(key: key, maxBytes: maxBytes) }
    }

    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? {
        try await noting(raw: true) { try await base.downloadToFile(key: key, targetURL: targetURL) }
    }

    func downloadBookPart(key: String, targetURL: URL, expectedBytes: Int) async throws -> HttpSyncKvFileFetched? {
        try await noting(raw: true) { try await base.downloadBookPart(key: key, targetURL: targetURL, expectedBytes: expectedBytes) }
    }

    func list(
        prefix: String?,
        since: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HttpSyncKvList {
        try await noting { try await base.list(prefix: prefix, since: since, cursor: cursor, limit: limit) }
    }

    func delete(key: String) async throws {
        try await noting { try await base.delete(key: key) }
        record(.delete(key: key))
    }

    func delete(key: String, ifMatch etag: String) async throws {
        try await noting { try await base.delete(key: key, ifMatch: etag) }
        record(.delete(key: key))
    }

    /// Nil means a successful PUT omitted its ETag, so an exact safety comparison is impossible.
    func expectedLegacyEtags(after baseline: [String: String]) -> [String: String]? {
        lock.withLock {
            var expected = baseline
            for mutation in mutations {
                switch mutation {
                case let .put(key, etag):
                    guard httpNeedsFullReconcile(key) else { continue }
                    guard let etag, !etag.isEmpty else { return nil }
                    expected[key] = etag
                case let .delete(key):
                    guard httpNeedsFullReconcile(key) else { continue }
                    expected.removeValue(forKey: key)
                }
            }
            return expected
        }
    }

    private func record(_ mutation: Mutation) {
        lock.withLock { mutations.append(mutation) }
    }

    /// Core turns a lost connection into an error without a status, except for bounded reads and
    /// downloads (`raw`). Theirs without a status is a local limit, which only stops that one key.
    private func noting<Value>(raw: Bool = false, _ request: () async throws -> Value) async throws -> Value {
        do {
            let value = try await request()
            lock.withLock { cutOff = false }
            return value
        } catch {
            let unanswered = (error as? HttpSyncError).map { !raw && $0.statusCode == nil } ?? false
            lock.withLock { cutOff = unanswered || httpSyncIsCutOff(error) }
            throw error
        }
    }
}
