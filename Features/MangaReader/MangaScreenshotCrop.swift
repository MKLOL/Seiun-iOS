//
//  MangaScreenshotCrop.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Ported from Android `features/mangareader/MangaScreenshotCrop.kt` plus the crop/encode
//  helpers from `MangaReaderScreen.kt`. The on-screen drag rectangle (host points) is mapped
//  to original image pixels by the page script's `imageCropFromHostRect`, then the source page
//  image FILE is cropped with CoreGraphics + a CGImageSource region/thumbnail downsample (so a
//  large scan is never fully decoded), encoded to PNG and wrapped in an `AiChatImage`.
//

import CoreGraphics
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// Minimum side of a usable crop, in both host and image pixels (matches Android).
nonisolated let mangaScreenshotCropMinSizePx = 32
/// Output crops are clamped to these limits before PNG encode (matches Android).
private nonisolated let mangaScreenshotOutputMaxEdgePx = 2048
private nonisolated let mangaScreenshotOutputMaxAreaPx = 4_000_000

/// A drag rectangle in host (on-screen) pixels.
nonisolated struct MangaScreenshotCropRect: Equatable {
    let left: Int
    let top: Int
    let right: Int
    let bottom: Int

    var width: Int { right - left }
    var height: Int { bottom - top }
}

/// Normalises a raw drag (start/end points) into a clamped, ordered rectangle inside the
/// container, rejecting anything smaller than `minSize` on either side.
nonisolated func normalizedMangaScreenshotCropRect(
    startX: CGFloat,
    startY: CGFloat,
    endX: CGFloat,
    endY: CGFloat,
    containerWidth: Int,
    containerHeight: Int,
    minSize: Int = mangaScreenshotCropMinSizePx
) -> MangaScreenshotCropRect? {
    guard containerWidth > 0, containerHeight > 0,
          let x0 = Int(exactly: min(startX, endX).rounded(.down)),
          let y0 = Int(exactly: min(startY, endY).rounded(.down)),
          let x1 = Int(exactly: max(startX, endX).rounded(.up)),
          let y1 = Int(exactly: max(startY, endY).rounded(.up)) else { return nil }
    let left = clampInt(x0, 0, containerWidth)
    let top = clampInt(y0, 0, containerHeight)
    let right = clampInt(x1, 0, containerWidth)
    let bottom = clampInt(y1, 0, containerHeight)
    let rect = MangaScreenshotCropRect(left: left, top: top, right: right, bottom: bottom)
    return (rect.width >= minSize && rect.height >= minSize) ? rect : nil
}

/// Source-image crop in intrinsic manga image pixels (as returned by the page script's
/// `imageCropFromHostRect`).
nonisolated struct MangaImageCropRect: Equatable {
    let left: Int
    let top: Int
    let right: Int
    let bottom: Int
    let pageIndex: Int

    var width: Int { right - left }
    var height: Int { bottom - top }
}

/// A drag belongs to one rendering of one page or spread. Keep the overlay in
/// control until the pixels are ready so a second tap cannot start another export.
@MainActor @Observable
final class MangaScreenshotCropSession {
    let page: Int
    let loadToken: Int
    private(set) var preparing = false
    private(set) var failed = false
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var ended = false

    init(page: Int, loadToken: Int) {
        self.page = page
        self.loadToken = loadToken
    }

    func cancel() {
        ended = true
        preparing = false
        request?.cancel()
        request = nil
    }

    @discardableResult
    func confirm(prepare: @escaping @MainActor () async -> (MangaImageCropRect, AiChatImage)?,
                 deliver: @escaping @MainActor (MangaImageCropRect, AiChatImage) -> Void) -> Task<Void, Never>? {
        guard !ended, !preparing else { return nil }
        preparing = true
        failed = false
        request = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await prepare()
            guard let self, !self.ended, !Task.isCancelled else { return }
            self.request = nil
            self.preparing = false
            guard let (crop, image) = result else { self.failed = true; return }
            self.ended = true
            deliver(crop, image)
        }
        return request
    }
}

/// ImageIO cannot interrupt a decode in progress. Limit memory to one page
/// even when the reader cancels and immediately selects a different area.
actor MangaScreenshotDecoder {
    static let shared = MangaScreenshotDecoder()

    func image(file: URL, crop: MangaImageCropRect) -> AiChatImage? {
        guard !Task.isCancelled, let png = cropMangaImageFilePng(imageFile: file, crop: crop),
              !Task.isCancelled else { return nil }
        return mangaScreenshotAiImage(pngData: png)
    }
}

/// Parses the JSON the page script's `imageCropFromHostRect` returns, returning `nil` when the
/// crop is missing or below the minimum size.
nonisolated func parseMangaImageCropRect(_ json: [String: Any]?) -> MangaImageCropRect? {
    guard let json,
          let left = intValue(json["left"]),
          let top = intValue(json["top"]),
          let right = intValue(json["right"]),
          let bottom = intValue(json["bottom"]),
          let pageIndex = intValue(json["pageIndex"]),
          pageIndex >= 0, left >= 0, top >= 0, right > left, bottom > top else {
        return nil
    }
    let crop = MangaImageCropRect(left: left, top: top, right: right, bottom: bottom, pageIndex: pageIndex)
    guard crop.width >= mangaScreenshotCropMinSizePx,
          crop.height >= mangaScreenshotCropMinSizePx else {
        return nil
    }
    return crop
}

/// ImageIO decodes the entire thumbnail before CGImage crops it. A tiny bubble
/// needs no output downsampling, but must not request the full archival scan.
/// At 4 bytes per pixel a 4096-square page fits the reader's 64 MiB decode budget.
nonisolated func mangaScreenshotDecodeEdge(imageWidth: Int, imageHeight: Int, cropWidth: Int, cropHeight: Int) -> Int {
    let scale = outputDownsampleScale(width: cropWidth, height: cropHeight)
    let desired = Double(max(imageWidth, imageHeight)) * scale
    return max(1, Int(min(4096, desired).rounded()))
}

/// Crops the `imageFile` to `crop` (in source-image pixels) and returns PNG bytes. Uses a
/// CGImageSource so a large scan is decoded at a reduced size where possible rather than fully.
nonisolated func cropMangaImageFilePng(imageFile: URL, crop: MangaImageCropRect) -> Data? {
    let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(imageFile as CFURL, sourceOptions) else { return nil }
    guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let rawWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
          let rawHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
          rawWidth > 0, rawHeight > 0 else {
        return nil
    }
    // The page and its OCR coordinates already reflect WebKit's EXIF transform.
    let swapsAxes = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
    let pixelWidth = swapsAxes ? rawHeight : rawWidth
    let pixelHeight = swapsAxes ? rawWidth : rawHeight

    let cropLeft = clampInt(crop.left, 0, pixelWidth)
    let cropTop = clampInt(crop.top, 0, pixelHeight)
    let cropRight = clampInt(crop.right, 0, pixelWidth)
    let cropBottom = clampInt(crop.bottom, 0, pixelHeight)
    let cropWidth = cropRight - cropLeft
    let cropHeight = cropBottom - cropTop
    guard cropWidth >= mangaScreenshotCropMinSizePx,
          cropHeight >= mangaScreenshotCropMinSizePx else {
        return nil
    }

    let thumbnailMaxEdge = mangaScreenshotDecodeEdge(imageWidth: pixelWidth, imageHeight: pixelHeight,
                                                     cropWidth: cropWidth, cropHeight: cropHeight)

    // Request the transform even at full resolution, including mirrored orientations.
    // A raw CGImageSourceCreateImageAtIndex would silently discard that transform.
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: thumbnailMaxEdge,
        kCGImageSourceCreateThumbnailWithTransform: true,
    ]
    guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }

    // Map the crop (in original pixels) into the decoded image's coordinate space.
    let decodeScaleX = Double(decoded.width) / Double(pixelWidth)
    let decodeScaleY = Double(decoded.height) / Double(pixelHeight)
    let regionX = Int((Double(cropLeft) * decodeScaleX).rounded(.down))
    let regionY = Int((Double(cropTop) * decodeScaleY).rounded(.down))
    let regionW = max(1, Int((Double(cropWidth) * decodeScaleX).rounded()))
    let regionH = max(1, Int((Double(cropHeight) * decodeScaleY).rounded()))
    let region = CGRect(
        x: clampInt(regionX, 0, decoded.width),
        y: clampInt(regionY, 0, decoded.height),
        width: min(regionW, decoded.width - clampInt(regionX, 0, decoded.width)),
        height: min(regionH, decoded.height - clampInt(regionY, 0, decoded.height))
    )
    guard region.width >= 1, region.height >= 1,
          let cropped = decoded.cropping(to: region) else {
        return nil
    }

    // Final downsample to the output budget if the cropped region is still large.
    let finalImage = downsample(cropped, scale: outputDownsampleScale(width: cropped.width, height: cropped.height)) ?? cropped
    return pngData(from: finalImage)
}

/// Builds an `AiChatImage` from PNG bytes for the screenshot-translation hook.
nonisolated func mangaScreenshotAiImage(pngData: Data) -> AiChatImage {
    AiChatImage(mimeType: "image/png", base64Data: pngData.base64EncodedString())
}

// MARK: - Private helpers

private nonisolated func outputDownsampleScale(width: Int, height: Int) -> Double {
    if width <= 0 || height <= 0 { return 1 }
    let area = Double(width) * Double(height)
    let edge = Double(max(width, height))
    let scale = min(
        1.0,
        Double(mangaScreenshotOutputMaxEdgePx) / edge,
        (Double(mangaScreenshotOutputMaxAreaPx) / area).squareRoot()
    )
    return scale
}

private nonisolated func downsample(_ image: CGImage, scale: Double) -> CGImage? {
    if scale >= 0.999 { return image }
    let targetWidth = max(mangaScreenshotCropMinSizePx, Int((Double(image.width) * scale).rounded()))
    let targetHeight = max(mangaScreenshotCropMinSizePx, Int((Double(image.height) * scale).rounded()))
    if targetWidth == image.width && targetHeight == image.height { return image }
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil,
        width: targetWidth,
        height: targetHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return image
    }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
    return context.makeImage() ?? image
}

private nonisolated func pngData(from image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        data as CFMutableData,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        return nil
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return data as Data
}

private nonisolated func clampInt(_ value: Int, _ lower: Int, _ upper: Int) -> Int {
    min(max(value, lower), upper)
}

private nonisolated func intValue(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber else { return nil }
    // WebKit sends JavaScript numbers. NSNumber's integer accessor can
    // saturate to Int.max for 2^63, so validate the floating-point value itself.
    return Int(exactly: number.doubleValue)
}
