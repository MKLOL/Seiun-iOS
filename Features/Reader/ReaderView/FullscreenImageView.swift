//
//  FullscreenImageView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import ImageIO
import SwiftUI

/// Decode only one full-screen illustration at a time. Dismissing a preview
/// cannot interrupt ImageIO mid-call, so check cancellation on both sides.
actor EPUBIllustrationPreview {
    static let shared = EPUBIllustrationPreview()

    func load(_ url: URL) -> CGImage? {
        guard !Task.isCancelled, url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0, !Task.isCancelled else { return nil }
        // Keep the original file for sharing. Limit the display copy to the
        // same 4096-pixel edge as a manga page decoded for translation.
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4_096,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
        return Task.isCancelled ? nil : image
    }
}

struct FullscreenImageView: View {
    let url: URL
    let backgroundColor: Color
    var onDismiss: () -> Void
    
    var body: some View {
        NavigationStack {
            IllustrationView(url: url)
                .id(url)
                .ignoresSafeArea()
                .background(backgroundColor.ignoresSafeArea())
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        ShareLink(item: url)
                    }
                    
                    if #available(iOS 26.0, *) {
                        ToolbarSpacer(.fixed, placement: .topBarTrailing)
                    }
                    
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                        }
                    }
                }
                .toolbarBackground(.hidden, for: .navigationBar)
        }
        .persistentSystemOverlays(.hidden)
        .statusBarHidden()
    }
}

private struct IllustrationView: View {
    let url: URL
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                ZoomableImage(image: image)
            } else if failed {
                ContentUnavailableView("Couldn’t open image", systemImage: "photo")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            guard image == nil else { return }
            let pixels = await EPUBIllustrationPreview.shared.load(url)
            guard !Task.isCancelled else { return }
            if let pixels { image = UIImage(cgImage: pixels) }
            else { failed = true }
        }
    }
}

private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    
    func makeUIView(context: Context) -> ImageScrollView {
        ImageScrollView(image: image)
    }
    
    func updateUIView(_ uiView: ImageScrollView, context: Context) {}
}

private final class ImageScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    
    init(image: UIImage) {
        super.init(frame: .zero)
        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
        
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        backgroundColor = .clear
        
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }
    
    required init?(coder: NSCoder) { fatalError() }
    
    override func layoutSubviews() {
        super.layoutSubviews()
        if zoomScale == minimumZoomScale,
           let size = imageView.image?.size, size.width > 0, size.height > 0 {
            let scale = min(bounds.width / size.width, bounds.height / size.height)
            let fitted = CGSize(width: size.width * scale, height: size.height * scale)
            imageView.frame = CGRect(origin: .zero, size: fitted)
            contentSize = fitted
        }
        centerImage()
    }
    
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }
    
    private func centerImage() {
        let horizontalOffset = max((bounds.width - contentSize.width) / 2, 0)
        let verticalOffset = max((bounds.height - contentSize.height) / 2, 0)
        imageView.center = CGPoint(
            x: contentSize.width / 2 + horizontalOffset,
            y: contentSize.height / 2 + verticalOffset
        )
    }
    
    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            // about 3x zoom
            let point = gesture.location(in: imageView)
            let size = bounds.size
            zoom(to: CGRect(
                x: point.x - size.width / 6,
                y: point.y - size.height / 6,
                width: size.width / 3,
                height: size.height / 3
            ), animated: true)
        }
    }
}
