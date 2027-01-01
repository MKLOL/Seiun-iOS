//
//  PictureViewport.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import ViewerCore

/// In expanded landscape on iPad, use spare space above the picture for subtitles
/// below it. Keep this stable between cues and leave the user's crop and zoom intact.
nonisolated struct VideoCaptionSpace {
    private let top: CGFloat?

    @MainActor init(in geometry: GeometryProxy, expanded: Bool) {
        let pad = expanded && UIDevice.current.userInterfaceIdiom == .pad && !ProcessInfo.processInfo.isiOSAppOnMac
        var corner: CGFloat = 0
        if pad, #available(iOS 27.0, *), let radii = geometry.concentricCornerRadii {
            corner = max(radii.topLeading, radii.topTrailing)
        }
        if pad, #available(iOS 26.0, *) {
            let insets = geometry.containerCornerInsets
            corner = max(corner, insets.topLeading.height, insets.topTrailing.height)
        }
        self.init(size: geometry.size, expandedPad: pad, corner: corner)
    }

    init(size: CGSize, expandedPad: Bool, corner: CGFloat) {
        guard expandedPad, size.width > size.height, size.height > 0 else { top = nil; return }
        // The Show controls button extends below the iPad's rounded corner.
        // Keep four points between its hit target and the first visible video row.
        let controlBottom = VideoPlayerChrome.expandedControlTop + VideoPlayerChrome.iconSize
        top = max(controlBottom + 4, corner.isFinite ? ceil(corner) + 1 : 0)
    }

    func place(_ layout: PictureLayout, reserveCaptionSpace: Bool = true) -> PictureLayout {
        // PictureLayout.fit centers the frame, so both bars together have twice
        // the upper margin. Keep a tight fit centered if the button cannot clear it.
        guard let top, layout.visible.minY * 2 >= top else { return layout }
        // With no subtitle track, leave a clear picture centered.
        guard reserveCaptionSpace || layout.visible.minY < top else { return layout }
        let dy = top - layout.visible.minY
        return PictureLayout(surface: layout.surface.offsetBy(dx: 0, dy: dy),
                             visible: layout.visible.offsetBy(dx: 0, dy: dy))
    }

    func inset(_ value: CGFloat, adjusted: Bool) -> CGFloat {
        // Keep the progress strip clear even when the system bottom safe area is zero.
        guard top != nil, !adjusted, value == MovieState.defaultSubtitleInset else { return value }
        return 2
    }
}

/// Clip the decoded canvas to the same picture rectangle used by subtitle and popup placement.
struct PictureViewport<Content: View>: View {
    let layout: PictureLayout
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .frame(width: layout.surface.width, height: layout.surface.height)
            .offset(x: layout.surface.midX - layout.visible.midX,
                    y: layout.surface.midY - layout.visible.midY)
            .frame(width: layout.visible.width, height: layout.visible.height)
            .clipped()
            .contentShape(Rectangle())
            .position(x: layout.visible.midX, y: layout.visible.midY)
    }
}
