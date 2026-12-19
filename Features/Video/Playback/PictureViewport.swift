//
//  PictureViewport.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import ViewerCore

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
