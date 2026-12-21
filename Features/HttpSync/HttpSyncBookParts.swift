// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit

/// Only for archives too large for one assembled KV value. Existing clients ignore
/// the versioned manifest leaf. v1 fixes the part size and derives every part key
/// from the verified ZIP identity, so no list of arbitrary URLs is ever followed.
nonisolated struct HttpSyncBookParts: Sendable {
    static let partSize = 32 * 1024 * 1024
    let threshold: Int64
    let partBytes: Int

    init(threshold: Int64 = 900 * 1024 * 1024, partBytes: Int = Self.partSize) {
        precondition(threshold >= 0 && partBytes > 0 && partBytes <= Self.partSize)
        self.threshold = threshold
        self.partBytes = partBytes
    }

    static func prefix(_ id: String, digest: String) -> String {
        "book-parts/v1/\(id)/\(digest.dropFirst("sha256:".count))/"
    }

    /// Publish the manifest only after every part has been accepted. Retrying
    /// the same archive reuses parts with a matching server SHA-256 and length.
    @concurrent func upload(_ zip: URL, id: String, digest: String, size: Int64,
                            transport: any HttpSyncKvTransport) async throws {
        let prefix = Self.prefix(id, digest: digest)
        var stored: [String: HttpSyncKvKeyMeta] = [:]
        try await transport.listAll(prefix: prefix, since: nil) { stored[$0.key] = $0 }
        let input = try FileHandle(forReadingFrom: zip)
        defer { try? input.close() }
        var offset: Int64 = 0
        while offset < size {
            try Task.checkCancellation()
            let key = prefix + "\(offset / Int64(partBytes)).part"
            let count = Int(min(Int64(partBytes), size - offset))
            guard let data = try input.read(upToCount: count), data.count == count else {
                throw HttpSyncError("The book archive changed while uploading.")
            }
            let hash = "sha256:" + SHA256.hash(data: data).lowercaseHex
            if stored[key]?.etag != hash || stored[key]?.size != count {
                let receipt = try await transport.put(key: key, contentType: "application/octet-stream", body: data)
                guard receipt.key == key, receipt.size == count, receipt.etag == hash else {
                    throw HttpSyncError("Book Sync could not verify a large book part.")
                }
            }
            offset += Int64(count)
        }
    }

    /// Keep memory bounded. Each part has its own background request checkpoint.
    /// The shared codec verifies the entire ZIP before it unpacks anything.
    @concurrent func download(_ zip: URL, id: String, manifest: HttpSyncPayloadManifest,
                              transport: any HttpSyncKvTransport) async throws {
        let prefix = Self.prefix(id, digest: manifest.sha256)
        let fm = FileManager.default
        let partial = zip.appendingPathExtension("assembling")
        // An interrupted download continues after the last whole part it appended. This folder
        // belongs to one archive, and the caller deletes it when the finished ZIP does not match.
        if !fm.fileExists(atPath: partial.path) { try Data().write(to: partial) }
        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }
        let kept = Int64(try output.seekToEnd())
        var offset = kept == manifest.sizeBytes ? kept : min(kept, manifest.sizeBytes) / Int64(partBytes) * Int64(partBytes)
        try output.truncate(atOffset: UInt64(offset))
        while offset < manifest.sizeBytes {
            try Task.checkCancellation()
            let name = "\(offset / Int64(partBytes)).part"
            let file = zip.deletingLastPathComponent().appendingPathComponent(name)
            let count = Int(min(Int64(partBytes), manifest.sizeBytes - offset))
            guard try await transport.downloadToFile(key: prefix + name, targetURL: file) != nil else {
                throw HttpSyncError("A large book part is missing. Try syncing again from the original device.")
            }
            defer { try? fm.removeItem(at: file) }
            guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == count else {
                throw HttpSyncError("A large book part has an unexpected size.")
            }
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            var remaining = count
            while remaining > 0 {
                try Task.checkCancellation()
                guard let data = try input.read(upToCount: min(remaining, 1024 * 1024)), !data.isEmpty else {
                    throw HttpSyncError("A large book part ended early.")
                }
                try output.write(contentsOf: data)
                remaining -= data.count
            }
            offset += Int64(count)
        }
        try Task.checkCancellation()
        try output.close()
        try fm.moveItem(at: partial, to: zip)
    }
}
