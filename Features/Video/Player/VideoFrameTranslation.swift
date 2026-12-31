// SPDX-License-Identifier: GPL-3.0-or-later

import ImageIO
import SwiftUI
import ViewerCore
#if canImport(Translation) && os(iOS) && !targetEnvironment(macCatalyst)
import Translation
#endif

/// Bind an explicit frame request to the paused player, including videos with no subtitle track.
@MainActor struct VideoFrameSource {
    let session: UUID
    let surface: UUID
    private let revision: Int?
    let time: Double

    init(_ playback: VideoPlaybackController) {
        session = playback.playbackSessionID
        surface = playback.videoSurfaceID
        revision = playback.settledSeekRevision
        time = playback.time
    }

    func current(_ playback: VideoPlaybackController) -> Bool {
        guard let revision, playback.settledSeekRevision == revision else { return false }
        return playback.playbackSessionID == session && playback.videoSurfaceID == surface &&
            playback.movie != nil && playback.hasVideo && !playback.intendsToPlay && !playback.isPlaying &&
            !playback.isBackgroundSuspended &&
            abs(playback.time - time) <= 0.05
    }

    func capture(_ playback: VideoPlaybackController) async -> Data? {
        await VideoMiningContext.capture(playback, isCurrent: { current(playback) })
    }
}

nonisolated enum VideoFrameOCR {
    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Normalized top-left image coordinates keep a drag aligned across size changes.
    static func selection(from start: CGPoint, to end: CGPoint, in size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite,
              start.x.isFinite, start.y.isFinite, end.x.isFinite, end.y.isFinite else { return nil }
        let box = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                         width: abs(end.x - start.x), height: abs(end.y - start.y))
            .intersection(CGRect(origin: .zero, size: size))
        guard box.width >= 12, box.height >= 12 else { return nil }
        return CGRect(x: box.minX / size.width, y: box.minY / size.height,
                      width: box.width / size.width, height: box.height / size.height)
    }

    /// Use the reader's Japanese-capable Vision request once, off the main actor.
    /// The temporary VLC image is already gone. No OCR sidecar or history entry is written.
    @concurrent static func read(_ bytes: Data, area: CGRect,
                                 recognize: MangaOCR.Recognizer = MangaOCR.recognize) async throws -> String {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw MangaOCR.Failure.recognitionFailed }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let pixels = area.applying(CGAffineTransform(scaleX: bounds.width, y: bounds.height)).integral.intersection(bounds)
        guard !pixels.isNull, !pixels.isEmpty, let crop = image.cropping(to: pixels) else { return "" }
        let lines = try recognize(crop, .accurate)
        try Task.checkCancellation()
        return lines.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

struct VideoFrameTranslation: View {
    let playback: VideoPlaybackController
    @Environment(\.dismiss) private var dismiss
    @State private var source: VideoFrameSource
    @State private var frame: Data?
    @State private var preview: UIImage?
    @State private var selecting = false
    @GestureState private var drag: CGRect?
    @State private var area = VideoFrameOCR.full
    @State private var request = UUID()
    @State private var loading = true
    @State private var recognized = ""
    @State private var failure: String?
    @State private var translating = false

    init(playback: VideoPlaybackController) {
        self.playback = playback
        _source = State(initialValue: VideoFrameSource(playback))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if source.current(playback) {
                        if let preview {
                            Image(uiImage: preview).resizable().scaledToFit()
                                .overlay { selectionOverlay }
                                .frame(maxWidth: .infinity, maxHeight: 380)
                                .accessibilityLabel("Captured video frame")
                                .accessibilityIdentifier("captured-frame-preview")
                            Label("Paused at \(TimeLabel.format(source.time))", systemImage: "pause.circle")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            areaControls
                        }
                        if loading {
                            ProgressView(frame == nil ? "Capturing frame…" : "Reading Japanese text…")
                                .accessibilityIdentifier("image-translation-status")
                        } else if let failure {
                            Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("image-translation-error")
                            Button("Try again") { rescan(area) }
                        } else if recognized.isEmpty {
                            Text("No text found. Try selecting a smaller area or pausing on a clearer frame.")
                                .foregroundStyle(.secondary)
                        } else {
                            Text(verbatim: recognized).textSelection(.enabled)
                                .accessibilityIdentifier("image-translation-result")
                            #if canImport(Translation) && os(iOS) && !targetEnvironment(macCatalyst)
                            Button("Translate text", systemImage: "character.bubble") {
                                playback.recordVideoEvent(.frameTranslation, source: area == VideoFrameOCR.full ? "whole" : "region")
                                translating = true
                            }
                                .seiunProminentButton()
                                .accessibilityIdentifier("image-translation-translate")
                                .translationPresentation(isPresented: $translating, text: recognized)
                            #endif
                        }
                        Text("Seiun reads the picture on this device. Only the recognized text is used for translation.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("The video changed. Close this sheet and pause on the frame you want to read.")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .seiunScreen()
            .navigationTitle("Translate frame")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("close-image-translation")
                }
            }
        }
        .task(id: request) { await scan(request) }
    }

    private var areaControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(selecting ? "Cancel selection" : "Select area", systemImage: "crop") { selecting.toggle() }
                    .accessibilityIdentifier("image-translation-select")
                if area != VideoFrameOCR.full {
                    Button("Whole frame") { rescan(VideoFrameOCR.full) }
                        .accessibilityIdentifier("image-translation-reset")
                }
            }
            .buttonStyle(.bordered)
            .disabled(loading)
            if selecting { Text("Drag a box around the text in the picture.").font(.footnote) }
        }
    }

    private var selectionOverlay: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let box = drag ?? area
            if selecting || box != VideoFrameOCR.full {
                Rectangle().strokeBorder(.yellow, lineWidth: 2)
                    .frame(width: box.width * size.width, height: box.height * size.height)
                    .position(x: box.midX * size.width, y: box.midY * size.height)
                    .allowsHitTesting(false)
            }
            if selecting {
                Color.clear.contentShape(Rectangle())
                    .highPriorityGesture(DragGesture(minimumDistance: 0)
                        .updating($drag) { value, rect, _ in
                            rect = VideoFrameOCR.selection(from: value.startLocation, to: value.location, in: size)
                        }
                        .onEnded { value in
                            if let region = VideoFrameOCR.selection(from: value.startLocation, to: value.location, in: size) {
                                rescan(region)
                            }
                        })
            }
        }
    }

    private func rescan(_ region: CGRect) {
        playback.recordVideoEvent(.frameSelection, source: region == VideoFrameOCR.full ? "whole" : "region",
                                  value: Double(region.width * region.height))
        translating = false
        selecting = false
        area = region
        recognized = ""
        failure = nil
        loading = true
        request = UUID()
    }

    private func scan(_ id: UUID) async {
        guard source.current(playback) else { return }
        defer { if request == id && !Task.isCancelled { loading = false } }
        if frame == nil {
            let bytes = await source.capture(playback)
            guard !Task.isCancelled, request == id, source.current(playback) else { return }
            guard let bytes, let image = UIImage(data: bytes) else {
                failure = "Couldn’t capture this frame. Wait for the picture to appear and try again."
                return
            }
            preview = image
            frame = bytes
        }
        guard let frame else { return }
        do {
            let text = try await VideoFrameOCR.read(frame, area: area)
            guard !Task.isCancelled, request == id, source.current(playback) else { return }
            recognized = text
        } catch {
            guard !Task.isCancelled, request == id, source.current(playback) else { return }
            failure = "Japanese text recognition is unavailable on this device right now."
        }
    }
}
