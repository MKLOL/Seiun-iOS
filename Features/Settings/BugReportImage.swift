// SPDX-License-Identifier: GPL-3.0-or-later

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
