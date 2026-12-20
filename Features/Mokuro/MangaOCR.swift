// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ImageIO
import Vision

/// Produces the reader's existing page format from a folder of scans. A blank page
/// is a real page even if Vision finds no words. Never write to the picked folder.
nonisolated enum MangaOCR {
    struct Line: Sendable {
        let text: String
        /// Vision coordinates are normalized with the origin at the bottom left.
        let bounds: CGRect
    }
    enum Mode: String, Sendable { case fast, accurate, images }
    typealias Recognizer = @Sendable (CGImage, Mode) throws -> [Line]

    private struct Volume: Encodable {
        let title: String
        let pages: [Page]
        let seiunTextSource: String
    }

    private struct Page: Encodable {
        let img_path: String
        let img_width: Int
        let img_height: Int
        let blocks: [Block]
    }

    private struct Block: Encodable {
        let box: [Int]
        let vertical: Bool
        let font_size: Int
        let lines: [String]
    }

    enum Failure: LocalizedError {
        case noImages
        case unreadable(String)
        case recognitionFailed

        var errorDescription: String? {
            switch self {
            case .noImages:
                "No manga pages found. Choose a folder, ZIP or CBZ containing page images."
            case .unreadable(let name):
                "Could not read the page image “\(name)”. Check the original file and try again."
            case .recognitionFailed:
                "Japanese text recognition is unavailable. Try again or choose Import images only."
            }
        }
    }

    static func images(in files: [URL]) -> [URL] {
        let formats: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "heif", "avif", "gif"]
        return files.filter {
            formats.contains($0.pathExtension.lowercased()) && !$0.pathComponents.contains("__MACOSX")
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    static func recognize(_ image: CGImage, mode: Mode) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        // Vision's .fast recognizer can be Latin-only. Keep the Japanese-capable
        // model and trade resolution, number of passes and language correction instead.
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = mode == .accurate
        request.minimumTextHeight = mode == .accurate ? 0.005 : 0.012
        do {
            let supported = try request.supportedRecognitionLanguages()
            guard supported.contains("ja-JP") else { throw Failure.recognitionFailed }
            request.recognitionLanguages = ["ja-JP", "en-US"].filter(supported.contains)
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            try Task.checkCancellation()
            throw Failure.recognitionFailed
        }
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return Line(text: candidate.string, bounds: observation.boundingBox)
        }
    }

    /// Work one page at a time, releasing decoded images and Vision objects between
    /// pages. The original pixels are copied separately by the shared importer.
    @concurrent static func sidecar(title: String, root: URL, images: [URL], mode: Mode,
                                    recognize: Recognizer,
                                    progress: @MainActor @Sendable (Int, Int) -> Void) async throws -> Data {
        guard !images.isEmpty else { throw Failure.noImages }
        var pages: [Page] = []
        for (i, url) in images.enumerated() {
            try Task.checkCancellation()
            await progress(i + 1, images.count)
            try Task.checkCancellation()
            let page = try autoreleasepool {
                let path = url.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                return try readPage(url, path: path, mode: mode, recognize: recognize)
            }
            pages.append(page)
        }
        try Task.checkCancellation()
        return try JSONEncoder().encode(Volume(title: title, pages: pages, seiunTextSource: mode.rawValue))
    }

    /// A full-page pass preserves dialogue crossing a crop boundary. Higher-detail
    /// passes find smaller type and contribute only new boxes, in page coordinates.
    static func lines(in image: CGImage, mode: Mode, recognize: Recognizer) throws -> [Line] {
        guard mode != .images else { return [] }
        var lines = try recognize(image, mode)
        guard mode == .accurate else { return lines }
        let w = image.width, h = image.height
        let tileWidth = w >= 768 ? w * 5 / 8 : w
        let tileHeight = h >= 768 ? h * 5 / 8 : h
        guard tileWidth < w || tileHeight < h else { return lines }
        for y in tileHeight == h ? [0] : [0, h - tileHeight] {
            for x in tileWidth == w ? [0] : [0, w - tileWidth] {
                try Task.checkCancellation()
                try autoreleasepool {
                    let crop = CGRect(x: x, y: y, width: tileWidth, height: tileHeight)
                    guard let part = image.cropping(to: crop) else { return }
                    for found in try recognize(part, mode) {
                        let box = found.bounds
                        // Ignore words cut off at an interior edge of the crop.
                        if x > 0 && box.minX < 0.01 || crop.maxX < CGFloat(w) && box.maxX > 0.99 ||
                            y > 0 && box.maxY > 0.99 || crop.maxY < CGFloat(h) && box.minY < 0.01 { continue }
                        let page = CGRect(
                            x: (crop.minX + box.minX * crop.width) / CGFloat(w),
                            y: (CGFloat(h) - crop.maxY + box.minY * crop.height) / CGFloat(h),
                            width: box.width * crop.width / CGFloat(w),
                            height: box.height * crop.height / CGFloat(h))
                        let duplicate = lines.contains { other in
                            let common = other.bounds.intersection(page)
                            guard !common.isNull else { return false }
                            let smaller = min(page.width * page.height, other.bounds.width * other.bounds.height)
                            return common.width * common.height > smaller * 0.5
                        }
                        if !duplicate { lines.append(Line(text: found.text, bounds: page)) }
                    }
                }
            }
        }
        return lines
    }

    private static func readPage(_ url: URL, path: String, mode: Mode, recognize: Recognizer) throws -> Page {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
              let attributes = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = attributes[kCGImagePropertyPixelWidth] as? Int,
              let h = attributes[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else {
            throw Failure.unreadable(url.lastPathComponent)
        }
        // WebKit displays EXIF orientation, so Vision and the saved coordinates must agree.
        let swapsAxes = (5...8).contains(attributes[kCGImagePropertyOrientation] as? Int ?? 1)
        let width = swapsAxes ? h : w, height = swapsAxes ? w : h
        var blocks: [Block] = []
        if mode != .images {
            let settings: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: mode == .fast ? 1_440 : 3_072
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, settings as CFDictionary) else {
                throw Failure.unreadable(url.lastPathComponent)
            }
            blocks = try lines(in: image, mode: mode, recognize: recognize).compactMap { line in
                let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let bounds = line.bounds.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                guard !text.isEmpty, !bounds.isEmpty, !bounds.isNull else { return nil }
                let left = Int((bounds.minX * CGFloat(width)).rounded(.down))
                let top = Int(((1 - bounds.maxY) * CGFloat(height)).rounded(.down))
                let right = Int((bounds.maxX * CGFloat(width)).rounded(.up))
                let bottom = Int(((1 - bounds.minY) * CGFloat(height)).rounded(.up))
                let vertical = bottom - top > right - left
                return Block(box: [left, top, right, bottom], vertical: vertical,
                             font_size: max(1, min(bottom - top, right - left)), lines: [text])
            }
        }
        return Page(img_path: path, img_width: width, img_height: height, blocks: blocks)
    }
}
