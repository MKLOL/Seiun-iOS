import Foundation
import CoreGraphics

/// The part of a decoded frame that should be shown, as fractions of the frame. Remastered anime
/// often carries a 4:3 picture inside a 16:9 canvas with the black pillars encoded into every frame,
/// so VLC (and this player) faithfully show bars that are not letterboxing at all.
public struct PictureCrop: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public static let full = PictureCrop(x: 0, y: 0, width: 1, height: 1)
    public var isFull: Bool { self == .full }

    /// The largest centered region of `frame` with the given width:height ratio.
    public static func aspect(_ ratio: Double, frame: CGSize) -> PictureCrop {
        guard ratio > 0, ratio.isFinite, frame.width > 0, frame.height > 0 else { return .full }
        let frameRatio = frame.width / frame.height
        if frameRatio > ratio + 0.001 {
            let width = ratio / frameRatio
            return PictureCrop(x: (1 - width) / 2, y: 0, width: width, height: 1)
        }
        if frameRatio < ratio - 0.001 {
            let height = frameRatio / ratio
            return PictureCrop(x: 0, y: (1 - height) / 2, width: 1, height: height)
        }
        return .full
    }

    /// The region in the frame's own pixel space.
    public func rect(in frame: CGSize) -> CGRect {
        CGRect(x: x * frame.width, y: y * frame.height, width: width * frame.width, height: height * frame.height)
    }

    /// Shrink around the center: zoom 1 keeps the region, 1.5 shows its middle two thirds.
    public func zoomed(_ zoom: Double) -> PictureCrop {
        guard zoom.isFinite, zoom > 1 else { return self }
        let zoomedWidth = width / zoom, zoomedHeight = height / zoom
        return PictureCrop(x: x + (width - zoomedWidth) / 2, y: y + (height - zoomedHeight) / 2, width: zoomedWidth, height: zoomedHeight)
    }

    /// Find the picture inside black borders in one frame. Returns nil for a blank frame or when
    /// the borders are too thin to be bars rather than encoder padding.
    public static func detect(width: Int, height: Int, threshold: Int = 24, minimumFraction: Double = 0.02, luma: (Int, Int) -> Int) -> PictureCrop? {
        guard case .picture(let lit) = scan(width: width, height: height, threshold: threshold, luma: luma) else { return nil }
        return bars(across: [lit], minimumFraction: minimumFraction)
    }

    /// The lit region of one frame. `luma(x, y)` is 0...255; a row or column counts as lit once
    /// any sample exceeds `threshold`. A frame with nothing above it proves nothing about bars.
    public static func scan(width: Int, height: Int, threshold: Int = 24, luma: (Int, Int) -> Int) -> PictureScan {
        guard width > 0, height > 0 else { return .blank }
        let rows = stride(from: 0, to: height, by: max(1, height / 64)), columns = stride(from: 0, to: width, by: max(1, width / 64))
        func columnHasPicture(_ x: Int) -> Bool { rows.contains { luma(x, $0) > threshold } }
        func rowHasPicture(_ y: Int) -> Bool { columns.contains { luma($0, y) > threshold } }
        guard let left = (0..<width).first(where: columnHasPicture), let right = (0..<width).last(where: columnHasPicture),
              let top = (0..<height).first(where: rowHasPicture), let bottom = (0..<height).last(where: rowHasPicture) else { return .blank }
        return .picture(PictureCrop(x: Double(left) / Double(width), y: Double(top) / Double(height),
                                    width: Double(right - left + 1) / Double(width), height: Double(bottom - top + 1) / Double(height)))
    }

    /// The bars that several frames of one video agree on: the union of their lit regions, so a
    /// dark scene in one frame cannot pass for a bar. Nil when the union reaches the edges or
    /// leaves less than `minimumFraction` of the frame, which is encoder padding, not bars.
    public static func bars(across lit: [PictureCrop], minimumFraction: Double = 0.02) -> PictureCrop? {
        guard let first = lit.first else { return nil }
        var minX = first.x, minY = first.y, maxX = first.x + first.width, maxY = first.y + first.height
        for region in lit.dropFirst() {
            minX = min(minX, region.x); minY = min(minY, region.y)
            maxX = max(maxX, region.x + region.width); maxY = max(maxY, region.y + region.height)
        }
        let union = PictureCrop(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard union.width >= 0.4, union.height >= 0.4 else { return nil }
        return (1 - union.width) + (1 - union.height) >= minimumFraction ? union : nil
    }
}

/// What one frame shows: nothing lit, or the region the lit pixels span.
public enum PictureScan: Equatable, Sendable {
    case blank
    case picture(PictureCrop)
}

/// Where to draw the whole frame so that only the wanted region is visible, aspect-fit and
/// centered inside a container. The surface must be clipped to `visible`, including during zoom.
public struct PictureLayout: Equatable, Sendable {
    public let surface: CGRect
    public let visible: CGRect
    public init(surface: CGRect, visible: CGRect) { self.surface = surface; self.visible = visible }

    /// Keep text centered on the picture, optionally using the free space beneath it.
    /// The container already excludes transport controls and unsafe screen edges.
    /// With portrait footage the picture can be narrower than a readable line, especially
    /// on a sideways phone. Use the black space beside it without changing the video crop.
    public func subtitleBounds(in container: CGSize, includeBottomMargin: Bool, minimumWidth: CGFloat = 0) -> CGRect {
        let width = min(container.width, max(visible.width, minimumWidth))
        let height = includeBottomMargin ? max(visible.height, container.height - visible.minY) : visible.height
        return CGRect(x: visible.midX - width / 2, y: visible.minY, width: width, height: height)
    }

    public static func fit(frame: CGSize, crop: PictureCrop, zoom: Double, in container: CGSize) -> PictureLayout {
        let all = CGRect(origin: .zero, size: container)
        guard frame.width > 0, frame.height > 0, container.width > 0, container.height > 0,
              crop.x.isFinite, crop.y.isFinite, crop.width.isFinite, crop.height.isFinite else { return PictureLayout(surface: all, visible: all) }
        let region = crop.zoomed(zoom).rect(in: frame)
        guard region.width > 0, region.height > 0 else { return PictureLayout(surface: all, visible: all) }
        let scale = min(container.width / region.width, container.height / region.height)
        guard scale.isFinite, scale > 0 else { return PictureLayout(surface: all, visible: all) }
        let visibleSize = CGSize(width: region.width * scale, height: region.height * scale)
        let visible = CGRect(x: (container.width - visibleSize.width) / 2, y: (container.height - visibleSize.height) / 2, width: visibleSize.width, height: visibleSize.height)
        let surface = CGRect(x: visible.minX - region.minX * scale, y: visible.minY - region.minY * scale, width: frame.width * scale, height: frame.height * scale)
        return PictureLayout(surface: surface, visible: visible)
    }
}
