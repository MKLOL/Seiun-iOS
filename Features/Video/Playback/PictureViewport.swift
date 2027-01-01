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
        // Older systems and some full-screen windows report no corner measurements.
        top = corner.isFinite && corner > 0 ? ceil(corner) + 1 : 32
    }

    func place(_ layout: PictureLayout) -> PictureLayout {
        guard let top, layout.visible.minY > top else { return layout }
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
