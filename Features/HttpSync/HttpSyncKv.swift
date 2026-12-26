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

    init(base: HttpSyncKvTransport) {
        self.base = base
    }

    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        let response = try await base.put(key: key, contentType: contentType, body: body)
        record(.put(key: key, etag: response.etag))
        return response
    }

    func put(key: String, contentType: String, body: Data, condition: HttpSyncKvWriteCondition) async throws -> HttpSyncKvWriteResponse {
        let response = try await base.put(key: key, contentType: contentType, body: body, condition: condition)
        record(.put(key: key, etag: response.etag))
        return response
    }

    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        let response = try await base.putFile(key: key, contentType: contentType, fileURL: fileURL)
        record(.put(key: key, etag: response.etag))
        return response
    }

    func get(key: String) async throws -> HttpSyncKvFetched? {
        try await base.get(key: key)
    }

    func getBounded(key: String, maxBytes: Int) async throws -> HttpSyncKvFetched? {
        try await base.getBounded(key: key, maxBytes: maxBytes)
    }

    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? {
        try await base.downloadToFile(key: key, targetURL: targetURL)
    }

    func downloadBookPart(key: String, targetURL: URL, expectedBytes: Int) async throws -> HttpSyncKvFileFetched? {
        try await base.downloadBookPart(key: key, targetURL: targetURL, expectedBytes: expectedBytes)
    }

    func list(
        prefix: String?,
        since: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HttpSyncKvList {
        try await base.list(prefix: prefix, since: since, cursor: cursor, limit: limit)
    }

    func delete(key: String) async throws {
        try await base.delete(key: key)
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
}
