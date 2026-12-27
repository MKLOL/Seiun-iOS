// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ImageIO
import Observation
import UIKit
import ViewerCore

/// Artwork is optional. A choice on this device wins over any connected library's cache.
/// No catalogue entry, video fingerprint or sync journal depends on a picture.
@MainActor @Observable
final class VideoShowArtwork {
    private let root: URL
    private let currentConfig: @MainActor () -> HttpSyncConfig?
    private let transport: @MainActor (HttpSyncConfig) -> any HttpSyncKvTransport
    private let files = ArtworkFiles()
    private let images: NSCache<NSURL, UIImage>
    // An on-screen tile can still own the image after NSCache evicts it. Reuse that
    // reference on redraw without retaining every poster the reader scrolls past.
    private let displayed = NSMapTable<NSURL, UIImage>.strongToWeakObjects()
    private let checked = NSCache<NSString, NSDate>()
    private enum LoadID: Hashable { case file(URL), remote(String) }
    @ObservationIgnored private var loads: [LoadID: Task<Void, Never>] = [:]
    @ObservationIgnored private var local: Set<URL> = []
    @ObservationIgnored private var edits: [URL: UUID] = [:]
    private(set) var revision = 0
    private(set) var refreshID: UInt64 = 0

    init(root: URL,
         images: NSCache<NSURL, UIImage> = NSCache(),
         currentConfig: @escaping @MainActor () -> HttpSyncConfig? = { HttpSyncSettingsStore.shared.currentConfig() },
         transport: @escaping @MainActor (HttpSyncConfig) -> any HttpSyncKvTransport = {
             HttpSyncKvClient(baseURL: $0.baseURL, bearerToken: $0.token)
         }) {
        self.root = root.appendingPathComponent("ShowArtwork", isDirectory: true)
        self.images = images
        self.currentConfig = currentConfig
        self.transport = transport
        images.countLimit = 40
        images.totalCostLimit = 32 * 1024 * 1024
        checked.countLimit = 1024
    }

    nonisolated static func key(for show: String) -> String {
        let id = VideoEpisode(show: show).showKey ?? ""
        // Keep the 64-character digest alone in its segment to fit Book Sync keys.
        return "videos/v1/artwork/" + ContentHash.text(id) + "/cover.jpg"
    }

    private func file(_ key: String, account: String? = nil) -> URL {
        root.appendingPathComponent(account ?? "Local", isDirectory: true)
            .appendingPathComponent(((key as NSString).deletingLastPathComponent as NSString).lastPathComponent + ".jpg", isDirectory: false)
    }

    func image(for show: String) -> UIImage? {
        _ = revision
        let key = Self.key(for: show)
        let choice = file(key)
        if local.contains(choice) { return cached(choice) }
        guard let config = currentConfig(), config.isConfigured else { return nil }
        return cached(file(key, account: config.account))
    }

    private func cached(_ url: URL) -> UIImage? {
        images.object(forKey: url as NSURL) ?? displayed.object(forKey: url as NSURL)
    }

    private func forget(_ url: URL) {
        images.removeObject(forKey: url as NSURL)
        displayed.removeObject(forKey: url as NSURL)
        revision &+= 1
    }

    /// The reader explicitly refreshed Book Sync. Cancel superseded requests so
    /// visible tiles don't join an old GET or accept its result after refreshing.
    func refresh() {
        for case .remote(let request) in loads.keys { invalidate(.remote(request)) }
        checked.removeAllObjects()
        refreshID &+= 1
    }

    /// Discover published covers on upgrade without disclosing even a hash of
    /// a local-only show. A failed or partial listing leaves offline art intact.
    func loadPublished(for shows: Set<String>) async {
        guard !shows.isEmpty, let config = currentConfig(), config.isConfigured else { return }
        var available: Set<String> = []
        do {
            try await transport(config).listAll(prefix: "videos/v1/artwork/", since: nil) { entry in
                if (entry.size ?? 0) <= ArtworkFiles.limit { available.insert(entry.key) }
            }
        } catch { return }
        for show in shows.sorted() where available.contains(Self.key(for: show)) {
            guard currentConfig() == config, !Task.isCancelled else { return }
            await load(show, remote: true)
        }
    }

    func hasLocal(_ show: String) -> Bool {
        _ = revision
        return local.contains(file(Self.key(for: show)))
    }

    func load(_ show: String, remote: Bool) async {
        guard !show.isEmpty, !Task.isCancelled else { return }
        let key = Self.key(for: show)
        let choice = file(key)
        let config = currentConfig()
        await restore(choice, picked: true)
        guard !local.contains(choice), !Task.isCancelled, let config, config.isConfigured,
              config == currentConfig() else { return }
        let cache = file(key, account: config.account)
        await restore(cache, picked: false)
        guard remote, !local.contains(choice), !Task.isCancelled, config == currentConfig() else { return }
        let request = cache.path + "#\(config.generation)"
        if let date = checked.object(forKey: request as NSString), date.timeIntervalSinceNow > -60 { return }
        await once(.remote(request)) { [self] in
            guard config == currentConfig(), !Task.isCancelled else { return }
            do {
                let result = try await transport(config).getBounded(key: key, maxBytes: ArtworkFiles.limit)
                guard config == currentConfig(), !Task.isCancelled else { return }
                if let result {
                    let picture = try await files.downloaded(result.body)
                    guard config == currentConfig(), !Task.isCancelled else { return }
                    cacheRemote(picture, at: cache)
                } else {
                    invalidate(.file(cache))
                    try? FileManager.default.removeItem(at: cache)
                    if cached(cache) != nil { forget(cache) }
                }
                checked.setObject(NSDate(), forKey: request as NSString)
            } catch {
                // Missing connectivity or a damaged replacement must leave the last good image intact.
            }
        }
    }

    func choose(_ url: URL, for show: String) async throws {
        guard !show.isEmpty else { throw HttpSyncError("Choose a show first.") }
        let choice = file(Self.key(for: show))
        let edit = UUID()
        edits[choice] = edit
        let picture = try await files.picked(url)
        try Task.checkCancellation()
        guard edits[choice] == edit else { throw CancellationError() }
        try save(picture.jpeg, at: choice, cache: false)
        invalidate(.file(choice))
        local.insert(choice)
        display(picture, at: choice)
    }

    func upload(_ show: String) async throws {
        guard !show.isEmpty, let config = currentConfig(), config.isConfigured else {
            throw HttpSyncError("Connect to Book Sync before uploading artwork.")
        }
        let key = Self.key(for: show)
        let choice = file(key)
        let edit = edits[choice]
        guard let picture = try? await files.read(choice) else {
            throw HttpSyncError("Choose artwork on this device before uploading.")
        }
        try Task.checkCancellation()
        guard currentConfig() == config, edits[choice] == edit else { throw CancellationError() }
        _ = try await transport(config).put(key: key, contentType: "image/jpeg", body: picture.jpeg)
        guard currentConfig() == config else { throw CancellationError() }
        let cache = file(key, account: config.account)
        let request = cache.path + "#\(config.generation)"
        invalidate(.remote(request))
        cacheRemote(picture, at: cache)
        checked.setObject(NSDate(), forKey: request as NSString)
    }

    func removeLocal(_ show: String) throws {
        let choice = file(Self.key(for: show))
        do { try FileManager.default.removeItem(at: choice) }
        catch CocoaError.fileNoSuchFile { }
        edits[choice] = UUID()
        invalidate(.file(choice))
        local.remove(choice)
        forget(choice)
    }

    /// Disk and network work have distinct keys so an offline load never waits for a GET.
    private func once(_ id: LoadID, _ action: @escaping @MainActor () async -> Void) async {
        if let task = loads[id] { return await task.value }
        let task = Task {
            await action()
            if !Task.isCancelled { loads[id] = nil }
        }
        loads[id] = task
        await task.value
    }

    private func invalidate(_ id: LoadID) {
        loads.removeValue(forKey: id)?.cancel()
    }

    private func restore(_ url: URL, picked: Bool) async {
        guard cached(url) == nil else { return }
        await once(.file(url)) { [self] in
            guard let picture = try? await files.read(url), !Task.isCancelled else { return }
            if picked { local.insert(url) }
            display(picture, at: url)
        }
    }

    private func cacheRemote(_ picture: ArtworkPicture, at url: URL) {
        invalidate(.file(url))
        try? save(picture.jpeg, at: url, cache: true)
        display(picture, at: url)
    }

    private func display(_ picture: ArtworkPicture, at url: URL) {
        let pixels = picture.pixels
        let image = UIImage(cgImage: pixels)
        displayed.setObject(image, forKey: url as NSURL)
        images.setObject(image, forKey: url as NSURL, cost: pixels.bytesPerRow * pixels.height)
        revision &+= 1
    }

    private func save(_ jpeg: Data, at url: URL, cache: Bool) throws {
        var directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if cache {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        try jpeg.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

private nonisolated struct ArtworkPicture: Sendable {
    let pixels: CGImage
    let jpeg: Data
}

/// Serialize Image I/O work away from the UI, even when several rows appear together.
private actor ArtworkFiles {
    static let limit = 2 * 1024 * 1024
    private let invalid = HttpSyncError("Choose a readable image up to 32 MB and 64 megapixels.")

    func picked(_ url: URL) throws -> ArtworkPicture {
        guard url.isFileURL else { throw invalid }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try decode(bytes(url, limit: 32 * 1024 * 1024), sanitize: true)
    }

    func downloaded(_ data: Data) throws -> ArtworkPicture {
        guard data.count <= Self.limit else { throw invalid }
        return try decode(data, sanitize: true)
    }

    func read(_ url: URL) throws -> ArtworkPicture {
        try decode(bytes(url, limit: Self.limit), sanitize: false)
    }

    private func bytes(_ url: URL, limit: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, (1...limit).contains(size) else { throw invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), data.count == size else { throw invalid }
        return data
    }

    private func decode(_ data: Data, sanitize: Bool) throws -> ArtworkPicture {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...16_384).contains(width), (1...16_384).contains(height), width * height <= 64_000_000,
              let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 768,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw invalid }
        if !sanitize { return ArtworkPicture(pixels: pixels, jpeg: data) }
        // Encode the oriented pixels alone. Never store or send the picked file's EXIF/GPS data.
        guard let jpeg = UIImage(cgImage: pixels).jpegData(compressionQuality: 0.84),
              jpeg.count <= Self.limit else { throw invalid }
        return ArtworkPicture(pixels: pixels, jpeg: jpeg)
    }
}
