//
//  PictureSampler.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import CoreGraphics
#if SEIUN_MAC_BUILD
import ImageIO
#endif
import VLCKit
import ViewerCore

/// Decodes single frames of a video at chosen positions through VLC's thumbnailer, on its own
/// media and player, so sampling never seeks, pauses, or resizes what the user is watching.
/// An actor rather than a main-actor object: releasing a thumbnailer joins VLC's worker
/// threads, which must never stall the main thread, so each one lives and dies off it.
actor PictureSampler {
    private let url: URL
    private let library: SharedVLCLibrary
    private let frame: CGSize
    init(url: URL, library: SharedVLCLibrary, frame: CGSize) { self.url = url; self.library = library; self.frame = frame }

    /// The lit region of the frame at `position`, a fraction of the whole file, or nil when VLC
    /// delivered no frame in time. The thumbnail keeps the frame's aspect so no padding is added.
    func scan(at position: Double, timeout: Duration = .seconds(15)) async -> PictureScan? {
        let image = await thumbnail(timeout: timeout) { thumbnailer in
            thumbnailer.snapshotPosition = Float(min(0.98, max(0.02, position)))
            // Bound both dimensions, including portrait and extreme pixel-aspect metadata.
            let size = frame.width > 0 && frame.height > 0 ? frame : CGSize(width: 16, height: 9)
            let scale = 480 / max(size.width, size.height)
            thumbnailer.thumbnailWidth = max(1, (scale * size.width).rounded())
            thumbnailer.thumbnailHeight = max(1, (scale * size.height).rounded())
        }
        return image.flatMap { PictureBounds.scan(image: $0) }
    }

    #if SEIUN_MAC_BUILD
    fileprivate func frame(at milliseconds: Int64) async -> CGImage? {
        await thumbnail(timeout: .seconds(15)) { thumbnailer in
            thumbnailer.snapshotTime = VLCTime(number: NSNumber(value: milliseconds))
            thumbnailer.preciseSeek = true
            thumbnailer.cropsToFit = false
            thumbnailer.thumbnailWidth = 1280
            thumbnailer.thumbnailHeight = 1280
        }
    }
    #endif

    private func thumbnail(timeout: Duration, configure: (VLCMediaThumbnailer) -> Void) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        guard let media = VLCMedia(url: url) else { return nil }
        let request = ThumbnailRequest()
        let thumbnailer = VLCMediaThumbnailer(media: media, delegate: request, andVLCLibrary: library.library)
        configure(thumbnailer)
        let watchdog = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            request.complete(nil)
        }
        // Only the sampler actor touches VLC. The cancellation handler may run
        // synchronously on the main thread, even while fetchThumbnail is starting.
        let image: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if request.install(finish: { continuation.resume(returning: $0) }) {
                    thumbnailer.fetchThumbnail()
                }
            }
        } onCancel: {
            request.complete(nil)
        }
        watchdog.cancel()
        if image == nil { thumbnailer.cancel() }
        await watchdog.value
        return Task.isCancelled ? nil : image
    }
}

/// The player's VLC library, handed to the sampler. VLCKit carries no concurrency annotations;
/// the library is created once and never changed afterwards.
nonisolated struct SharedVLCLibrary: @unchecked Sendable {
    let library: VLCLibrary
    init(_ library: VLCLibrary) { self.library = library }
}

/// Per playback session. Replacing a scan still has to drain the cancelled
/// decoder before a later Close or file-presenter handoff can release the URL.
@MainActor final class VideoPictureDetection {
    private var current: Task<Void, Never>?

    @discardableResult
    func start(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = cancel()
        let task = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
        current = task
        return task
    }

    @discardableResult
    func cancel() -> Task<Void, Never>? {
        current?.cancel()
        return current
    }
}

/// Resumes its continuation exactly once, whichever of VLC's callbacks, the watchdog, or a
/// cancellation arrives first; VLC may call back from its own thread.
nonisolated private final class ThumbnailRequest: NSObject, VLCMediaThumbnailerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: ((CGImage?) -> Void)?
    private var completed = false
    private var result: CGImage?
    /// Installs the continuation callback; returns false if cancellation or completion already happened.
    func install(finish: @escaping (CGImage?) -> Void) -> Bool {
        let immediate: (done: Bool, image: CGImage?) = lock.withLock {
            if completed { return (true, result) }
            pending = finish
            return (false, nil)
        }
        if immediate.done { finish(immediate.image); return false }
        return true
    }
    func complete(_ image: CGImage?) {
        let finish: ((CGImage?) -> Void)? = lock.withLock {
            guard !completed else { return nil }
            completed = true
            result = image
            let callback = pending
            pending = nil
            return callback
        }
        finish?(image)
    }
    func mediaThumbnailerDidTimeOut(_ thumbnailer: VLCMediaThumbnailer) { complete(nil) }
    func mediaThumbnailer(_ thumbnailer: VLCMediaThumbnailer, didFinishThumbnail thumbnail: CGImage) {
        // In VLC a28 the immutable CGImage's provider retains the decoded picture.
        // Keep the image alive while the sampler processes it off the callback thread.
        complete(thumbnail)
    }
}

#if SEIUN_MAC_BUILD
/// VLC thumbnails are encoded pixels. Keep the display size (including pixel aspect)
/// and the encoded-to-display transform even after the original movie is closed.
nonisolated struct StudyFrameGeometry: Codable, Sendable {
    fileprivate let size: CGSize
    private let transform: UInt32
    fileprivate var orientation: CGImagePropertyOrientation {
        CGImagePropertyOrientation(rawValue: transform) ?? .up
    }

    init(_ geometry: VideoDisplayGeometry) {
        size = geometry.size
        // No swapped axes to compensate for here. The thumbnailer returns source pixels.
        transform = geometry.snapshotOrientation(for: .zero).rawValue
    }
}

nonisolated enum StudyFrameCapture {
    private static let library = SharedVLCLibrary(VLCLibrary(options: [
        "--quiet", "--no-audio", "--no-metadata-network-access"
    ]))

    /// The export loop awaits each frame. No player, drawable, or playback seek is involved.
    @concurrent static func jpeg(movie: LocalMovie, root: URL, time: Double, crop: PictureCrop,
                                 geometry: StudyFrameGeometry) async -> Data? {
        guard !Task.isCancelled, time.isFinite, (0..<36_000_000).contains(time) else { return nil }
        let source: URL
        if let name = movie.localVideoFile {
            source = root.appendingPathComponent("Media").appendingPathComponent(name)
        } else {
            guard let linked = try? MediaImporter.resolveBookmark(movie.bookmark) else { return nil }
            source = linked.url
        }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard source.isFileURL, (try? ContentHash.movie(at: source)) == movie.id else { return nil }
        let sampler = PictureSampler(url: source, library: library, frame: geometry.size)
        guard let image = await sampler.frame(at: Int64((time * 1000).rounded())),
              !Task.isCancelled, (try? ContentHash.movie(at: source)) == movie.id else { return nil }
        return VideoMiningContext.picture(image: image, crop: crop, size: geometry.size,
                                          orientation: geometry.orientation)
    }
}
#endif
