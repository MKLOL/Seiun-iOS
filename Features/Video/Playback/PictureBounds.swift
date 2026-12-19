//
//  PictureBounds.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import CoreGraphics
import ImageIO
import ViewerCore

/// Reads a VLC snapshot as 8-bit luma and hands it to the portable border scan. Nil when the
/// file is not a readable image or the image cannot be drawn.
nonisolated enum PictureBounds {
    static func scan(at url: URL) -> PictureScan? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return scan(image: image)
    }
    static func scan(image: CGImage) -> PictureScan? {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self), stride = context.bytesPerRow
        return PictureCrop.scan(width: width, height: height) { x, y in Int(pixels[y * stride + x]) }
    }
}
