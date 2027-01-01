// SPDX-License-Identifier: GPL-3.0-or-later

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Keep only the image a person can review in the report. Discard the original
/// container, auxiliary images, metadata and any pixels hidden by transparency.
nonisolated struct BugReportImage: Sendable {
    static let maximumBytes = 4 * 1024 * 1024
    let jpeg: Data
    let pixels: CGImage

    static func sanitized(_ data: Data) throws -> BugReportImage {
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...16_384).contains(width), (1...16_384).contains(height), width * height <= 64_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2_560,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary),
              max(image.width, image.height) <= 2_560,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CocoaError(.fileReadCorruptFile) }

        try Task.checkCancellation()
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)

        guard let pixels = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        // Try a lower quality for unusually detailed screenshots before giving up.
        for quality in [0.88, 0.72, 0.55] {
            try Task.checkCancellation()
            let bytes = NSMutableData()
            guard let encoder = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(encoder, pixels, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(encoder) else { throw CocoaError(.fileWriteUnknown) }
            if bytes.length <= maximumBytes { return BugReportImage(jpeg: bytes as Data, pixels: pixels) }
        }
        throw CocoaError(.fileWriteUnknown)
    }
}

/// Own only the re-encoded attachment. A draft and an in-flight upload can share
/// it, and releasing the last reference deletes it without touching the source.
nonisolated final class BugReportVideo: Sendable {
    let url: URL
    let byteCount: Int
    let duration: Double

    private init(url: URL, byteCount: Int, duration: Double) {
        self.url = url
        self.byteCount = byteCount
        self.duration = duration
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    enum Failure: LocalizedError, Equatable {
        case unreadable, exportFailed, tooLarge(Int)

        var errorDescription: String? {
            switch self {
            case .unreadable: "Choose a playable video from Photos or Files."
            case .exportFailed: "Couldn’t prepare the video. Check your available storage or try a shorter clip."
            case .tooLarge(let limit):
                "The video is too large. Trim it to fit the \(limit / 1_048_576) MB limit and try again."
            }
        }
    }

    /// Always make a fresh MP4 from the primary picture and sound. Never copy
    /// source metadata, alternate tracks, hidden captions or external references.
    @concurrent static func prepare(_ source: URL, maximumBytes: Int) async throws -> BugReportVideo {
        try Task.checkCancellation()
        guard source.isFileURL, maximumBytes > 0,
              (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw Failure.unreadable }
        let asset = AVURLAsset(url: source, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let composition = AVMutableComposition()
        let videoRange: CMTimeRange
        do {
            guard let picture = try await asset.loadTracks(withMediaType: .video).first,
                  let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw Failure.unreadable }
            videoRange = try await picture.load(.timeRange)
            guard videoRange.duration.seconds.isFinite, videoRange.duration.seconds > 0 else { throw Failure.unreadable }
            try track.insertTimeRange(videoRange, of: picture, at: .zero)
            track.preferredTransform = try await picture.load(.preferredTransform)
            for audio in try await asset.loadTracks(withMediaType: .audio) {
                guard try await audio.load(.isEnabled) else { continue }
                let overlap = CMTimeRangeGetIntersection(videoRange, otherRange: try await audio.load(.timeRange))
                guard overlap.isValid, !overlap.isEmpty else { continue }
                guard let sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw Failure.unreadable }
                try sound.insertTimeRange(overlap, of: audio, at: CMTimeSubtract(overlap.start, videoRange.start))
                break
            }
        } catch {
            try Task.checkCancellation()
            throw Failure.unreadable
        }

        try Task.checkCancellation()
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPreset1280x720)
        else { throw Failure.unreadable }
        exporter.metadata = []
        exporter.fileLengthLimit = Int64(maximumBytes)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("seiun-report-\(UUID().uuidString).mp4")
        do {
            try await exporter.export(to: url, as: .mp4)
            try Task.checkCancellation()
            // AVFoundation's length limit is an estimate. Enforce the server's
            // actual byte budget before previewing or staging an upload.
            guard let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0
            else { throw Failure.exportFailed }
            guard bytes <= maximumBytes else { throw Failure.tooLarge(maximumBytes) }
            return BugReportVideo(url: url, byteCount: bytes, duration: videoRange.duration.seconds)
        } catch {
            try? FileManager.default.removeItem(at: url)
            try Task.checkCancellation()
            if let failure = error as? Failure { throw failure }
            if (error as? AVError)?.code == .maximumFileSizeReached { throw Failure.tooLarge(maximumBytes) }
            throw Failure.exportFailed
        }
    }
}
