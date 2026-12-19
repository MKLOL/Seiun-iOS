//
//  PictureSampler.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import CoreGraphics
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
        guard let media = VLCMedia(url: url) else { return nil }
        let request = ThumbnailRequest()
        let thumbnailer = VLCMediaThumbnailer(media: media, delegate: request, andVLCLibrary: library.library)
        thumbnailer.snapshotPosition = Float(min(0.98, max(0.02, position)))
        let width: CGFloat = 480
        thumbnailer.thumbnailWidth = width
        thumbnailer.thumbnailHeight = frame.width > 0 && frame.height > 0 ? (width * frame.height / frame.width).rounded() : 270
        let cancellation = ThumbnailCancellation(thumbnailer: thumbnailer)
        let watchdog = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            request.complete(nil); cancellation.cancel()
        }
        defer { watchdog.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.finish = { continuation.resume(returning: $0) }
                thumbnailer.fetchThumbnail()
            }
        } onCancel: {
            request.complete(nil); cancellation.cancel()
        }
    }
}

/// The player's VLC library, handed to the sampler. VLCKit carries no concurrency annotations;
/// the library is created once and never changed afterwards.
nonisolated struct SharedVLCLibrary: @unchecked Sendable {
    let library: VLCLibrary
    init(_ library: VLCLibrary) { self.library = library }
}

/// VLCKit carries no concurrency annotations. As in Hoshi Video, the watchdog and a cancelled
/// task both ask the thumbnailer to stop from outside the sampler while it waits for a frame.
nonisolated private struct ThumbnailCancellation: @unchecked Sendable {
    let thumbnailer: VLCMediaThumbnailer
    func cancel() { thumbnailer.cancel() }
}

/// Resumes its continuation exactly once, whichever of VLC's callbacks, the watchdog, or a
/// cancellation arrives first; VLC may call back from its own thread.
nonisolated private final class ThumbnailRequest: NSObject, VLCMediaThumbnailerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: ((PictureScan?) -> Void)?
    var finish: ((PictureScan?) -> Void)? {
        get { lock.withLock { pending } }
        set { lock.withLock { pending = newValue } }
    }
    func complete(_ scan: PictureScan?) {
        let finish = lock.withLock { let finish = pending; pending = nil; return finish }
        finish?(scan)
    }
    func mediaThumbnailerDidTimeOut(_ thumbnailer: VLCMediaThumbnailer) { complete(nil) }
    func mediaThumbnailer(_ thumbnailer: VLCMediaThumbnailer, didFinishThumbnail thumbnail: CGImage) {
        // The image belongs to the thumbnailer; read it before returning.
        complete(PictureBounds.scan(image: thumbnail))
    }
}
