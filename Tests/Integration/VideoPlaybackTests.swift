import AVFoundation
import CoreImage
import SQLite3
import SwiftUI
import XCTest
import UIKit
import WebKit
import ViewerCore
import VLCKit
@testable import Sui_Manga

nonisolated final class VideoPlaybackTests: XCTestCase {
    private static var localMovie: URL? {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"].map { URL(fileURLWithPath: $0) }
        #else
        // Only --clips transfers a file. In both generated suites the QA
        // identity is the same, and a nil source asks playing() to synthesize it.
        guard HoshiAutomation.isDeviceAcceptance, Bundle.main.bundleIdentifier == "com.ristache.seiun.qa.Hoshi-Reader",
              ProcessInfo.processInfo.environment["SEIUN_EXTERNAL_CLIPS_ONLY"] == "1" else { return nil }
        return URL.cachesDirectory.appending(path: "SeiunTestClips/001.mp4")
        #endif
    }

    private static let subtitles = """
    1
    00:00:00,200 --> 00:00:02,800
    猫が好きです。

    2
    00:00:03,400 --> 00:00:05,600
    － 学校(がっこう)へ行く
    """

    func testDisplaySizeUsesPixelAspectBeforeApplyingRotationOrReflection() {
        let encoded = CGSize(width: 1280, height: 720)
        func display(_ orientation: VLCMediaOrientation, _ width: UInt32, _ height: UInt32) -> CGSize {
            VideoDisplayGeometry(pixels: encoded, orientation: orientation, pixelWidth: width, pixelHeight: height).size
        }
        for orientation: VLCMediaOrientation in [.topLeft, .topRight, .bottomLeft, .bottomRight] {
            XCTAssertEqual(display(orientation, 1, 1), encoded)
            XCTAssertEqual(display(orientation, 3, 4), CGSize(width: 960, height: 720))
        }
        for orientation: VLCMediaOrientation in [.leftTop, .leftBottom, .rightTop, .rightBottom] {
            XCTAssertEqual(display(orientation, 1, 1), CGSize(width: 720, height: 1280))
            XCTAssertEqual(display(orientation, 3, 4), CGSize(width: 720, height: 960))
        }
        XCTAssertEqual(display(.topLeft, 0, 1), encoded)
        XCTAssertEqual(display(.rightTop, 1, 0), CGSize(width: 720, height: 1280))
        XCTAssertEqual(display(.topLeft, 4, 3).width, 1280.0 * 4 / 3, accuracy: 0.001)
    }

    func testOnlyRotatedAnamorphicVideoNeedsRendererCorrection() {
        let pixels = CGSize(width: 1280, height: 720)
        func scale(_ orientation: VLCMediaOrientation, _ width: UInt32, _ height: UInt32) -> CGSize {
            VideoDisplayGeometry(pixels: pixels, orientation: orientation, pixelWidth: width, pixelHeight: height).rendererScale
        }
        let identity = CGSize(width: 1, height: 1)
        XCTAssertEqual(scale(.bottomRight, 3, 4), identity)
        XCTAssertEqual(scale(.rightBottom, 1, 1), identity)
        XCTAssertEqual(scale(.leftTop, 1, 0), identity)
        XCTAssertEqual(scale(.leftBottom, 3, 4), CGSize(width: 16.0 / 9, height: 1))
        XCTAssertEqual(scale(.rightTop, 4, 3), CGSize(width: 1, height: 16.0 / 9))
    }

    func testBarDetectionMapsRawSnapshotIntoDisplayedVideo() {
        let source = PictureCrop(x: 0.25, y: 0.125, width: 0.625, height: 0.5)
        let cases: [(VLCMediaOrientation, Double, Double, Double, Double)] = [
            (.topLeft, 0.25, 0.125, 0.625, 0.5),
            (.topRight, 0.125, 0.125, 0.625, 0.5),
            (.bottomLeft, 0.25, 0.375, 0.625, 0.5),
            (.bottomRight, 0.125, 0.375, 0.625, 0.5),
            (.leftTop, 0.125, 0.25, 0.5, 0.625),
            (.leftBottom, 0.125, 0.125, 0.5, 0.625),
            (.rightTop, 0.375, 0.25, 0.5, 0.625),
            (.rightBottom, 0.375, 0.125, 0.5, 0.625)
        ]
        for (orientation, x, y, w, h) in cases {
            let geometry = VideoDisplayGeometry(pixels: CGSize(width: 1280, height: 720),
                                                orientation: orientation, pixelWidth: 3, pixelHeight: 4)
            XCTAssertEqual(geometry.displayCrop(source), PictureCrop(x: x, y: y, width: w, height: h))
            XCTAssertEqual(geometry.displayCrop(.full), .full)
        }
    }

    func testRotatedVideoFitsWindowAndCropsInDisplayCoordinates() {
        let frame = VideoDisplayGeometry(pixels: CGSize(width: 1280, height: 720),
                                         orientation: .leftBottom, pixelWidth: 3, pixelHeight: 4).size
        let portrait = CGSize(width: 600, height: 800)
        let fitted = PictureLayout.fit(frame: frame, crop: .full, zoom: 1, in: portrait)
        XCTAssertEqual(fitted.visible, CGRect(origin: .zero, size: portrait))
        let window = CGSize(width: 1200, height: 600)
        let wide = PictureLayout.fit(frame: frame, crop: .full, zoom: 1, in: window)
        XCTAssertEqual(wide.visible, CGRect(x: 375, y: 0, width: 450, height: 600))
        let crop = PictureCrop.aspect(4.0 / 3.0, frame: frame)
        let cropped = PictureLayout.fit(frame: frame, crop: crop, zoom: 1, in: window)
        XCTAssertEqual(cropped.visible, CGRect(x: 200, y: 0, width: 800, height: 600))
        XCTAssertEqual(cropped.surface.midY, window.height / 2, accuracy: 0.001)
    }

    func testExpandedIPadLiftsVideoWithoutChangingItsCropOrSubtitleAnchor() {
        let frame = CGSize(width: 1920, height: 1080)
        for size in [CGSize(width: 1210, height: 814), CGSize(width: 1280, height: 960), CGSize(width: 1366, height: 1004)] {
            let space = VideoCaptionSpace(size: size, expandedPad: true, corner: 30.5)
            for crop in [PictureCrop.full, PictureCrop(x: 0.04, y: 0.09, width: 0.94, height: 0.85)] {
                let fit = PictureLayout.fit(frame: frame, crop: crop, zoom: 1.25, in: size)
                let raised = space.place(fit)
                XCTAssertEqual(raised.visible.minY, 56, accuracy: 0.001)
                XCTAssertLessThan(raised.visible.maxY, fit.visible.maxY)
                XCTAssertEqual(raised.visible.size, fit.visible.size)
                XCTAssertEqual(raised.visible.minX, fit.visible.minX)
                XCTAssertEqual(raised.surface, fit.surface.offsetBy(dx: 0, dy: 56 - fit.visible.minY))
                XCTAssertEqual(raised.subtitleBounds(in: size, includeBottomMargin: true).maxY, size.height, accuracy: 0.001)
                XCTAssertEqual(VideoCaptionSpace(size: size, expandedPad: true, corner: 0).place(fit), raised)
            }
        }
    }

    func testExpandedIPadClearsShowControlsWithoutClippingThePictureOrMovingSubtitles() {
        let frame = CGSize(width: 1920, height: 1080)
        let controlBottom = VideoPlayerChrome.expandedControlTop + VideoPlayerChrome.iconSize
        // The mini has enough total letterbox, but its centered upper bar alone is too small.
        for size in [CGSize(width: 1280, height: 960), CGSize(width: 1158, height: 736)] {
            let fit = PictureLayout.fit(frame: frame, crop: .full, zoom: 1, in: size)
            let space = VideoCaptionSpace(size: size, expandedPad: true, corner: 28)
            let picture = space.place(fit)
            XCTAssertEqual(picture.visible.minY - controlBottom, 4, accuracy: 0.001)
            let plain = space.place(fit, reserveCaptionSpace: false)
            XCTAssertEqual(plain, fit.visible.minY >= controlBottom + 4 ? fit : picture)
            XCTAssertGreaterThanOrEqual(plain.visible.minY, controlBottom + 4)
            XCTAssertEqual(picture.visible.size, fit.visible.size)
            XCTAssertEqual(picture.surface, picture.visible)
            XCTAssertLessThanOrEqual(picture.visible.maxY, size.height)
            let captions = picture.subtitleBounds(in: size, includeBottomMargin: true)
            XCTAssertEqual(captions.maxY, size.height, accuracy: 0.001)
        }
    }

    func testCaptionSpacePreservesManualInsetsAndUnexpandedOrTightPlayers() {
        let size = CGSize(width: 1210, height: 814)
        let frame = CGSize(width: 1920, height: 1080)
        let fit = PictureLayout.fit(frame: frame, crop: .full, zoom: 1, in: size)
        for space in [VideoCaptionSpace(size: size, expandedPad: false, corner: 32),
                      VideoCaptionSpace(size: CGSize(width: 814, height: 1210), expandedPad: true, corner: 32)] {
            XCTAssertEqual(space.place(fit), fit)
            XCTAssertEqual(space.inset(4, adjusted: false), 4)
        }
        let space = VideoCaptionSpace(size: size, expandedPad: true, corner: 60)
        XCTAssertEqual(space.place(fit).visible.minY, 61, accuracy: 0.001)
        XCTAssertEqual(space.inset(4, adjusted: false), 2)
        for value: CGFloat in [0, 4, 16, 160] {
            XCTAssertEqual(space.inset(value, adjusted: true), value)
        }
        for pixels in [CGSize.zero, CGSize(width: 720, height: 1280), CGSize(width: 1920, height: 1220)] {
            let tight = PictureLayout.fit(frame: pixels, crop: .full, zoom: 1, in: size)
            XCTAssertEqual(space.place(tight), tight)
        }
    }

    func testTranslationButtonTracksWidestCueWithoutShrinkingShortLinesTwice() {
        let short = CGRect(x: 0, y: 0, width: 105, height: 66)
        for width: CGFloat in [264, 320, 375, 720, 1200, 1600] {
            let original = VideoCaptionLayout(width: width, boxes: [short], translated: false)
            XCTAssertEqual(original.captionOffset, 0)
            XCTAssertEqual(original.viewportWidth, width)
            let single = VideoCaptionLayout(width: width, boxes: [short], translated: true)
            XCTAssertEqual(single.captionOffset, 0)
            XCTAssertEqual(single.buttonOffset, short.width / 2 + 8 + 22)
            let wrapped = CGRect(x: 0, y: 74, width: width - 52, height: 320)
            let pair = VideoCaptionLayout(width: width, boxes: [short, wrapped], translated: true)
            XCTAssertEqual(single.viewportWidth, pair.viewportWidth, "Measuring a cue must not reflow WebKit")
            XCTAssertEqual(pair.viewportWidth, wrapped.width)
            XCTAssertGreaterThanOrEqual(width / 2 + pair.captionOffset - wrapped.width / 2, 0)
            XCTAssertEqual(pair.buttonOffset - 22, pair.captionOffset + wrapped.width / 2 + 8)
            XCTAssertLessThanOrEqual(pair.buttonOffset + 22, width / 2)
        }
    }

    @MainActor func testVideoCardsLeaveTheWholeCaptionViewportClear() {
        let screen = CGSize(width: 808, height: 350)
        let top: CGFloat = 133
        let anchor = VideoCaptionLayout.lookupAnchor(word: CGRect(x: 280, y: 195, width: 24, height: 30),
            line: CGRect(x: 0, y: -25, width: 780, height: 620),
            viewport: CGRect(x: 0, y: top, width: screen.width, height: 203))
        XCTAssertEqual(anchor, CGRect(x: 280, y: top, width: 24, height: 203))
        for fullWidth in [false, true] {
            let layout = PopupLayout(selectionRect: anchor,
                screenSize: screen, maxWidth: 400, maxHeight: 320, isVertical: false,
                isFullWidth: fullWidth, bottomInset: screen.height - top)
            XCTAssertLessThanOrEqual(layout.frame.maxY, top)
            XCTAssertGreaterThan(layout.frame.height, 90)
        }
    }

    /// A new video and its subtitle file, added together, play through VLC inside the app: the
    /// clock runs, the line on screen follows it, a pause holds, a seek lands, and what was set
    /// for the video is still there when the library is read again.
    @MainActor func testStudyNotesPreserveVocabularyLinesAndRemoveRemoteLinks() throws {
        let notes = "I read a book.\n• 本 — book\n• 読む — read\n[More](https://example.com)"
        let content = try VideoStudyNotesParser().attributedString(for: notes)
        XCTAssertEqual(String(content.characters), "I read a book.\n• 本 — book\n• 読む — read\nMore")
        XCTAssertNil(content.link)
    }

    #if SEIUN_MAC_BUILD
    @MainActor func testMacStudyPreviewsKeepDialogueWithoutWordTablesOrLinks() throws {
        let track = try SubtitleTrack(data: Data(Self.subtitles.utf8), filename: "study.srt")
        let cue = try XCTUnwrap(track.cues.first)
        let previews = StudyWindowPreviews()
        let notes = "I **like** [cats](https://example.com).\n| Word | Meaning |\n|---|---|\n| 猫 | cat |\nGrammar: が"
        let imported = VideoTranslationPage.Line(cue: cue, markdown: notes)
        XCTAssertEqual(previews.text(for: imported, saved: [cue.id: "Older version"]), "I like cats.")
        let missing = VideoTranslationPage.Line(cue: cue, markdown: nil)
        XCTAssertNil(previews.text(for: missing, saved: [:]))
        XCTAssertNil(previews.text(for: missing, saved: [cue.id: "| Word | Meaning |\n|---|---|\n| 猫 | cat |"]))
        XCTAssertEqual(previews.text(for: missing, saved: [cue.id: "Hello!\nGoodbye!"]), "Hello!\nGoodbye!")
        XCTAssertEqual(previews.text(for: missing, saved: [cue.id: "New text"]), "New text")
    }

    @MainActor func testMacStudyHistorySkipsActiveLinesAndFollowsPinnedSelection() throws {
        let srt = (0..<12).map { i in
            String(format: "%d\n00:00:%02d,000 --> 00:00:%02d,000\n日本語%d\n", i + 1, i, i + 2, i)
        }.joined(separator: "\n")
        let track = try SubtitleTrack(data: Data(srt.utf8), filename: "overlap.srt")
        var translations = [String: String]()
        for (i, cue) in track.cues.enumerated() where i != 8 && i != 9 { translations[cue.id] = "Line \(i)" }
        let page = try XCTUnwrap(VideoTranslationPage(movieID: "movie", track: track,
            visible: track.active(at: 11.5), translations: translations, pausedAt: 11.5))
        let previews = StudyWindowPreviews()
        let rows = previews.previous(in: page, selection: nil, saved: [track.cues[9].id: "New translation"])
        XCTAssertEqual(rows.map(\.index), [9, 7, 6, 5, 4, 3])
        XCTAssertEqual(rows.first?.text, "New translation")
        XCTAssertEqual(previews.previous(in: page, selection: 2, saved: [:]).map(\.text), ["Line 1", "Line 0"])
        XCTAssertTrue(previews.previous(in: page, selection: 0, saved: [:]).isEmpty)
    }

    @MainActor func testMacStudyHistoryTracksForwardAndBackwardJumpsUnderASign() throws {
        let srt = """
        1
        00:00:00,000 --> 00:00:20,000
        看板

        2
        00:00:03,000 --> 00:00:04,000
        会話
        """
        let track = try SubtitleTrack(data: Data(srt.utf8), filename: "sign.srt")
        let translations = [track.cues[0].id: "Sign", track.cues[1].id: "Hello"]
        let previews = StudyWindowPreviews()
        var frame = StudyWindowFrame()
        for (time, expected) in [(1.0, [String]()), (6.0, ["Hello"]), (1.0, [])] {
            let visible = track.active(at: time)
            frame = try XCTUnwrap(frame.updated(track: track, time: time, delay: 0, cues: visible))
            let page = try XCTUnwrap(VideoTranslationPage(movieID: "film", track: track, visible: frame.cues,
                translations: translations, pausedAt: frame.time))
            XCTAssertEqual(page.opened.map(\.markdown), ["Sign"])
            XCTAssertEqual(page.recent.count, expected.count + 1)
            XCTAssertEqual(previews.previous(in: page, selection: nil, saved: [:]).map(\.text), expected)
            XCTAssertNil(frame.updated(track: track, time: time + 0.1, delay: 0, cues: visible),
                         "Do not re-render the study window for every clock tick")
        }
    }

    @MainActor func testMacStudyTrackSwitchWithUnchangedSignAndCount() throws {
        let srt = """
        1
        00:00:00,000 --> 00:00:30,000
        看板

        2
        00:00:02,000 --> 00:00:03,000
        会話
        """
        let later = srt.replacingOccurrences(of: "02,000", with: "08,000")
            .replacingOccurrences(of: "03,000", with: "09,000")
        let a = try SubtitleTrack(data: Data(srt.utf8), filename: "first.srt")
        let b = try SubtitleTrack(data: Data(later.utf8), filename: "second.srt")
        let first = try XCTUnwrap(StudyWindowFrame().updated(track: a, time: 4, delay: 0, cues: a.active(at: 4)))
        XCTAssertEqual(first.cues, b.active(at: 15))
        XCTAssertNil(first.updated(track: a, time: 15, delay: 0, cues: a.active(at: 15)))
        let next = try XCTUnwrap(first.updated(track: b, time: 15, delay: 0, cues: b.active(at: 15)))
        let page = try XCTUnwrap(VideoTranslationPage(movieID: "test", track: b, visible: next.cues,
            translations: [:], pausedAt: next.time))
        XCTAssertEqual(page.recent.last?.cue, b.cues.last)
    }

    @MainActor func testMacStudyPinnedHistoryRefreshesTextAndDelay() throws {
        let track = try SubtitleTrack(data: Data(Self.subtitles.utf8), filename: "pin.srt")
        let first = track.cues[0], last = track.cues[1]
        let page = try XCTUnwrap(VideoTranslationPage(movieID: "film", track: track, visible: [last],
            translations: [first.id: "Old version"], pausedAt: 4))
        let updated = page.refreshing(translations: [first.id: "Replacement", last.id: "New"], delay: 0.75)
        XCTAssertEqual(updated.id, page.id)
        XCTAssertEqual(updated.recent.map(\.id), page.recent.map(\.id))
        XCTAssertEqual(updated.openingIndex, page.openingIndex)
        XCTAssertEqual(updated.currentLine(at: 0).markdown, "Replacement")
        XCTAssertEqual(updated.currentLine(at: page.openingIndex).markdown, "New")
        XCTAssertEqual(updated.opened.last?.markdown, "New")
        XCTAssertEqual(updated.videoTime(for: first), first.start + 0.75, accuracy: 0.001)
        XCTAssertEqual(StudyWindowPreviews().previous(in: updated, selection: nil, saved: [:]).map(\.text), ["Replacement"])
        let removed = updated.refreshing(translations: [:], delay: -1)
        XCTAssertNil(removed.currentLine(at: 0).markdown)
        XCTAssertNil(removed.opened.first?.markdown)
        XCTAssertEqual(removed.videoTime(for: first), 0)
        XCTAssertEqual(page.currentLine(at: 0).markdown, "Old version")
    }

    @MainActor func testMacStudyWindowFollowsOverlapsAndKeepsTheWholeStudyCard() throws {
        let overlap = Self.subtitles.replacingOccurrences(of: "00:00:02,800", with: "00:00:04,800")
        let track = try SubtitleTrack(data: Data(overlap.utf8), filename: "overlap.srt")
        let playback = VideoPlaybackController()
        playback.track = track
        let notes = "I'm going to school.\n\n| Word | Meaning |\n|---|---|\n| 学校 | school |\n\nGrammar: に"
        let second = try XCTUnwrap(track.cues.last)
        playback.subtitleTranslations = [second.id: notes]
        playback.keepLastSubtitle = false
        playback.delay = -4
        XCTAssertNil(playback.liveTranslationPage(movieID: "movie"))
        playback.translationWindowOpen = true
        let page = try XCTUnwrap(playback.liveTranslationPage(movieID: "movie"))
        XCTAssertEqual(page.opened.map(\.cue), track.cues)
        XCTAssertEqual(page.opened.map(\.markdown), [nil, notes])
        XCTAssertEqual(page.recent.map(\.cue), track.cues)
        XCTAssertEqual(page.currentLine(at: page.openingIndex).cue, second)

        // Let the subtitles on the picture disappear without losing the last study row.
        playback.delay = -6
        XCTAssertTrue(playback.displayedCues.isEmpty)
        XCTAssertEqual(playback.liveTranslationPage(movieID: "movie")?.opened.map(\.cue), [second])
        playback.delay = -1
        XCTAssertEqual(playback.liveTranslationPage(movieID: "movie")?.recent.count, 1)
        XCTAssertEqual(page.currentLine(at: page.openingIndex).markdown, notes, "An older selection must not slide")
        playback.track = try SubtitleTrack(data: Data(Self.subtitles.utf8), filename: "original.srt")
        XCTAssertNil(playback.liveTranslationPage(movieID: "movie"))
        playback.subtitleTranslations = [:]
        XCTAssertEqual(playback.liveTranslationPage(movieID: "movie")?.opened.map(\.markdown), [nil])
        playback.translationWindowOpen = false
        XCTAssertNil(playback.liveTranslationPage(movieID: "movie"))
        XCTAssertEqual(playback.displayedCues.count, 1)
    }
    #endif

    /// Read one pixel of our generated gray ramp from the active renderer.
    /// A decoder can submit new pictures while the screen still shows the old one.
    @MainActor private struct SyntheticMotionProbe {
        private func displayLayer(in layer: CALayer) -> AVSampleBufferDisplayLayer? {
            if let display = layer as? AVSampleBufferDisplayLayer { return display }
            for child in layer.sublayers ?? [] {
                if let display = displayLayer(in: child) { return display }
            }
            return nil
        }
        private let context = CIContext(options: [.cacheIntermediates: false])

        /// Decide before seeking or pausing. Losing the display layer later must fail the test.
        func canReadPixels(in decoder: VLCMediaPlayer) throws -> Bool {
            let first = gray(in: decoder)
            if Bundle.main.bundleIdentifier == "com.ristache.seiun.qa.Hoshi-Reader" {
                _ = try XCTUnwrap(first, "Expected rendered video in the QA bundle.")
            } else if first == nil {
                print("Synthetic movie: renderer readback unavailable, checking VLC clocks and A/V output.")
            }
            return first != nil
        }

        func gray(in decoder: VLCMediaPlayer) -> UInt8? {
            guard let view = decoder.drawable as? UIView, let layer = displayLayer(in: view.layer),
                  let buffer = layer.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
            let image = CIImage(cvPixelBuffer: buffer)
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: 32, y: 32, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return pixel[0]
        }
    }

    /// Only generated ramps have a known changing picture. Keep this check out of
    /// the real player, where a still scene is perfectly valid.
    private struct SyntheticMotionInterval {
        let readPixels: Bool
        let after: Double
        let frames: Int
        let audio: Int
        var lastGray: UInt8?
        var changes = 0

        mutating func advanced(time: Double, displayed: Int, buffers: Int, gray: UInt8?) -> Bool {
            if readPixels {
                guard let gray else {
                    lastGray = nil
                    changes = 0
                    return false
                }
                guard lastGray != gray else { return false }
                if lastGray != nil { changes += 1 }
                lastGray = gray
                guard changes >= 2 else { return false }
            }
            return time > after && displayed > frames + 4 && buffers > audio + 4
        }
    }

    func testFrozenOrMissingPictureFailsDespiteMovingAudioAndClock() {
        var interval = SyntheticMotionInterval(readPixels: true, after: 11, frames: 100, audio: 10)
        for i in 1...12 {
            XCTAssertFalse(interval.advanced(time: 10 + Double(i), displayed: 100 + 24 * i,
                                              buffers: 10 + 50 * i, gray: 100))
        }
        XCTAssertFalse(interval.advanced(time: 23, displayed: 410, buffers: 650, gray: 110))
        XCTAssertFalse(interval.advanced(time: 24, displayed: 430, buffers: 700, gray: nil))
        // Old changes cannot carry over when the layer comes back.
        XCTAssertFalse(interval.advanced(time: 25, displayed: 450, buffers: 750, gray: 120))
        XCTAssertFalse(interval.advanced(time: 26, displayed: 470, buffers: 800, gray: 130))
        XCTAssertTrue(interval.advanced(time: 27, displayed: 490, buffers: 850, gray: 140))
        XCTAssertFalse(interval.advanced(time: 28, displayed: 510, buffers: 900, gray: 140))
    }

    @MainActor func testRapidSeekBurstsKeepLastTargetAndMotion() async throws {
        let folder = try Self.folder()
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        // Always synthesize both tracks, even when SEIUN_REPORT_MOVIE is set.
        // Longer groups of pictures exercise preroll far from a keyframe.
        let fixture = try await Self.handoffMedia(in: folder, seconds: 48, animateBrightness: true,
                                                  keyframeIntervalSeconds: 5)
        let imported = await library.importURLs([fixture.movie])
        let movie = try XCTUnwrap(imported)
        let playback = try await play(movie, in: library)
        let decoder = playback.player
        let session = playback.playbackSessionID
        let surface = playback.videoSurfaceID
        try await Self.wait(10, "seekable video with picture and audio output") {
            decoder.isSeekable && playback.duration > 45 && playback.hasVideo &&
                playback.displayedPictures > 4 && playback.playedAudioBuffers > 4
        }
        let probe = SyntheticMotionProbe()
        let readPixels = try probe.canReadPixels(in: decoder)

        func burst(_ positions: [Double], waitForPreview: Bool = false) async throws {
            let revision = try XCTUnwrap(playback.settledSeekRevision)
            let target = try XCTUnwrap(positions.last)
            let wasPlaying = playback.intendsToPlay
            let originalClass: AnyClass = try XCTUnwrap(object_getClass(decoder))
            ReplayCommandsPlayer.targets = []
            object_setClass(decoder, ReplayCommandsPlayer.self)
            defer { object_setClass(decoder, originalClass) }
            // Deliberately do not yield to the poll timer between requests.
            for position in positions { playback.seek(position) }
            XCTAssertEqual(playback.time, target, accuracy: 0.01)
            XCTAssertNil(playback.settledSeekRevision)
            XCTAssertEqual(playback.intendsToPlay, wasPlaying)
            let expected = revision + positions.count
            if waitForPreview {
                try await Self.wait(6, "paused preview at \(target)") {
                    playback.settledSeekRevision == expected && decoder.state == .paused
                }
                XCTAssertFalse(playback.intendsToPlay)
                XCTAssertEqual(ReplayCommandsPlayer.targets, [PlaybackSeek.milliseconds(target)])
                XCTAssertEqual(playback.time, target, accuracy: 0.5)
                XCTAssertNil(playback.error)
            }
            let started = ProcessInfo.processInfo.systemUptime
            if !wasPlaying { playback.play() }
            func clock() -> Double { Double(decoder.time.intValue) / 1000 }
            try await Self.wait(8, "last seek to \(target) to reach the decoder") {
                playback.settledSeekRevision == expected && playback.isPlaying && playback.hasVideo &&
                    clock() >= target - 0.5
            }
            if !wasPlaying {
                XCTAssertEqual(ReplayCommandsPlayer.targets.last, PlaybackSeek.milliseconds(target))
                XCTAssertTrue(ReplayCommandsPlayer.targets.allSatisfy { $0 == PlaybackSeek.milliseconds(target) },
                              "Superseded previews must not reach a paused decoder")
            }
            // Ignore the preview and check two independent output batches.
            // Measure progress from landing so preroll does not count as playback.
            let landed = ProcessInfo.processInfo.systemUptime
            for interval in 1...2 {
                let decoded = playback.decodedPictures
                var motion = SyntheticMotionInterval(readPixels: readPixels, after: clock() + 0.75,
                    frames: playback.displayedPictures, audio: playback.playedAudioBuffers)
                var nextSample = 0.0
                let stage = "target \(target), interval \(interval)"
                try await Self.wait(5, "fresh picture, sound and clock at " + stage) {
                    let now = ProcessInfo.processInfo.systemUptime
                    guard now >= nextSample else { return false }
                    nextSample = now + 0.2
                    return motion.advanced(time: clock(), displayed: playback.displayedPictures,
                        buffers: playback.playedAudioBuffers, gray: readPixels ? probe.gray(in: decoder) : nil)
                        && playback.decodedPictures > decoded + 4
                }
                let now = ProcessInfo.processInfo.systemUptime
                if readPixels { print("Synthetic seek burst \(stage), \(motion.changes) rendered changes") }
                XCTAssertGreaterThanOrEqual(clock(), target + (now - landed) - 1.5, stage)
                XCTAssertLessThanOrEqual(clock(), target + (now - started) + 1.5, stage)
                XCTAssertEqual(playback.time, clock(), accuracy: 1, stage)
                XCTAssertEqual(playback.settledSeekRevision, expected, stage)
                XCTAssertEqual(playback.playbackSessionID, session, stage)
                XCTAssertEqual(playback.videoSurfaceID, surface, stage)
                XCTAssertTrue(playback.player === decoder, stage)
                XCTAssertNil(playback.error, stage)
            }
        }
        // Each final target differs from every superseded request by at least 5 s.
        playback.pauseForStudy()
        try await Self.wait(5, "study pause") { decoder.state == .paused }
        try await burst([8.2, 13.2, 18.2, 23.2, 18.2, 23.2, 28.2])
        try await burst([39.6, 34.6, 29.6, 34.6, 29.6, 24.6, 19.6])
        playback.pause()
        try await Self.wait(5, "system pause") { decoder.state == .paused }
        try await burst([34.4, 29.4, 24.4, 19.4, 14.4, 9.4], waitForPreview: true)
    }

    @MainActor func testPausedFiveSecondJumpsKeepPictureAndSoundMoving() async throws {
        let folder = try Self.folder()
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        let movie: LocalMovie
        // A misconfigured QA launch must fail before it can omit the renderer
        // assertions or read a host fixture. Only a simulator can use a host path.
        let deviceQA = Bundle.main.bundleIdentifier == "com.ristache.seiun.qa.Hoshi-Reader"
        guard !deviceQA || HoshiAutomation.isDeviceAcceptance else {
            return XCTFail("The QA bundle requires HOSHI_DEVICE_ACCEPTANCE for the rendered motion test.")
        }
        #if targetEnvironment(simulator)
        let hostMovie = deviceQA ? nil : ProcessInfo.processInfo.environment["SEIUN_REPORT_MOVIE"]
        #else
        let hostMovie: String? = nil
        #endif
        if let path = hostMovie, !path.isEmpty {
            // Only the requested file. Avoid copying a whole movie or probing nearby subtitles.
            let source = URL(fileURLWithPath: path)
            let linked = try await Task.detached { try MediaImporter.linkVideo(source) }.value
            movie = LocalMovie(id: linked.id, title: "Seek test", bookmark: linked.bookmark, addedAt: Date())
        } else {
            // The first device QA clip can be only 15 s long. Generate our own silent audio track.
            let fixture = try await Self.handoffMedia(in: folder, seconds: 65, animateBrightness: true)
            let imported = await library.importURLs([fixture.movie])
            movie = try XCTUnwrap(imported)
        }
        let playback = try await play(movie, in: library)
        let decoder = playback.player
        let session = playback.playbackSessionID
        try await Self.wait(10, "seekable video with decoded picture and audio output") {
            playback.duration > 0 && decoder.isSeekable && playback.hasVideo &&
                playback.displayedPictures > 2 && playback.playedAudioBuffers > 2
        }
        guard playback.duration >= 60 else { return XCTFail("SEIUN_REPORT_MOVIE requires at least a minute for the five-second jumps.") }
        // Never inspect pixels from a user-supplied movie.
        let probe = SyntheticMotionProbe()
        let rendered = (hostMovie ?? "").isEmpty ? try probe.canReadPixels(in: decoder) : false
        // Start at the reported 11:09 position when the fixture is long enough.
        let start = playback.duration > 700 ? 669 : playback.duration / 2
        playback.seek(start)
        try await Self.wait(8, "initial position") { playback.settledSeekRevision != nil && playback.time > start + 1 }
        XCTAssertLessThan(playback.time, start + 4)

        @discardableResult func jump(_ count: Int, study: Bool = false) async throws -> Double {
            if study { playback.pauseForStudy() } else { playback.pause() }
            try await Self.wait(2, "manual pause") { decoder.state == .paused }
            let requested = playback.time + Double(count * 5)
            for _ in 0..<abs(count) {
                playback.seek(playback.time + (count > 0 ? 5 : -5))
                try await Task.sleep(for: .milliseconds(175))
            }
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertFalse(playback.intendsToPlay)
            XCTAssertEqual(playback.time, requested, accuracy: 0.05)
            playback.play()
            return requested
        }
        func checkMotion(from target: Double, rate: Double = 1) async throws {
            let started = ProcessInfo.processInfo.systemUptime
            try await Self.wait(3, "seek to \(target) at \(rate)×") {
                playback.settledSeekRevision != nil && playback.isPlaying && playback.hasVideo &&
                    abs(decoder.rate - Float(rate)) < 0.02
            }
            // Ignore the initial seek preview. Require fresh output twice after it.
            try await Task.sleep(for: .milliseconds(500))
            for interval in 0..<2 {
                let frames = playback.displayedPictures, decoded = playback.decodedPictures
                let audio = playback.playedAudioBuffers
                let stage = "target \(target) at \(rate)× interval \(interval + 1)"
                // VLC publishes some counters in one-second source batches (1.33 s
                // of wall time at 0.75×). Cover one batch plus two 100 ms poll ticks.
                let samples = Int(ceil(10 / min(1, rate))) + 2
                var gray: UInt8?
                var changes = 0
                for _ in 0..<samples {
                    try await Task.sleep(for: .milliseconds(100))
                    if rendered {
                        let next = try XCTUnwrap(probe.gray(in: decoder))
                        if let gray, gray != next { changes += 1 }
                        gray = next
                    }
                }
                if rendered {
                    print("Synthetic jumps \(stage), \(changes) rendered changes in \(samples) samples")
                    XCTAssertGreaterThanOrEqual(changes, samples / 2, "Rendered motion at " + stage)
                }
                XCTAssertGreaterThan(playback.displayedPictures, frames + 4, stage)
                XCTAssertGreaterThan(playback.decodedPictures, decoded + 4, stage)
                XCTAssertGreaterThan(playback.playedAudioBuffers, audio + 4, stage)
            }
            // Allow one second for preroll and batched clocks. Use actual elapsed time
            // so a delayed test task doesn't look like a jump to the wrong scene.
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            XCTAssertEqual(playback.time, target + elapsed * rate, accuracy: max(1, rate))
            XCTAssertEqual(decoder.rate, Float(rate), accuracy: 0.02)
            XCTAssertNil(playback.error)
            XCTAssertTrue(playback.player === decoder)
            XCTAssertEqual(playback.playbackSessionID, session)
        }
        // The B key and live replay can be followed immediately by another jump.
        // Only the last seek should take effect, on the existing playing session.
        let cue = try XCTUnwrap(SubtitleTrack(data: Data(Self.subtitles.utf8), filename: "cue.srt").cues.last)
        playback.playSubtitle(cue)
        playback.seek(start)
        try await checkMotion(from: start)

        let target = try await jump(4, study: true)
        try await checkMotion(from: target)
        // System pauses release the audio session. The silent test backend activates synchronously.
        try await jump(-3)
        try await Task.sleep(for: .milliseconds(420))
        let rewound = try await jump(-5)
        for _ in 0..<2 {
            try await Task.sleep(for: .milliseconds(550))
            playback.pause()
            try await Task.sleep(for: .milliseconds(700))
            playback.play()
        }
        XCTAssertEqual(playback.time, rewound, accuracy: 2, "Two brief plays should stay near the final preview")
        try await checkMotion(from: playback.time)

        // Long keyframe intervals exposed a separate preroll timing bug on
        // ordinary playing seeks above and below 1×. Check both output queues.
        for speed in [0.75, 1.5] {
            playback.setSpeed(speed)
            let earlier = playback.duration > 700 ? 657.580 : start - 11.420
            for position in [earlier + 1.8, earlier] {
                playback.seek(position)
                try await checkMotion(from: position, rate: speed)
            }
        }
    }

    /// A subtitle cannot hold a blank line, so the grammar note stands right below the word table.
    @MainActor func testANoteBelowTheWordTableIsNotItsLastRow() throws {
        func parts(_ notes: String, _ parse: @MainActor (String) throws -> AttributedString = VideoStudyNotesParser().attributedString) throws -> (rows: [String], text: [String]) {
            var rows: [Int: String] = [:], text: [Int: String] = [:]
            let content = try parse(notes)
            for run in content.runs {
                let piece = String(content[run.range].characters), kinds = run.presentationIntent?.components ?? []
                if let row = kinds.first(where: { if case .tableRow = $0.kind { true } else if case .tableHeaderRow = $0.kind { true } else { false } }) {
                    rows[row.identity, default: ""] += piece + " "
                } else {
                    text[kinds.first?.identity ?? 0, default: ""] += piece
                }
            }
            func inOrder(_ parts: [Int: String]) -> [String] { parts.sorted { $0.key < $1.key }.map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) } }
            return (inOrder(rows), inOrder(text))
        }
        let study = "Lovely.\n| Word | Reading |\n|---|---|\n| 今日 | きょう |\n| は | は |\nGrammar: は sets the topic.\nMore."
        let lesson = try parts(study)
        XCTAssertEqual(lesson.rows, ["Word Reading", "今日 きょう", "は は"])
        XCTAssertEqual(lesson.text, ["Lovely.", "Grammar: は sets the topic.\nMore."])
        let last = try parts("| Word | Reading |\n|---|---|\n| 本 | ほん |")
        XCTAssertEqual(last.rows, ["Word Reading", "本 ほん"])
        XCTAssertEqual(last.text, [])
        // A table without outer pipes has no line that could tell a note from a row.
        XCTAssertEqual(try parts("A | B\n--- | ---\nx | y").rows, ["A B", "x y"])
        XCTAssertEqual(try parts("| A | B |\n--- | ---\n| x | y |").rows, ["A B", "x y"])
        let reply = TranslationMarkdownParser().attributedString
        XCTAssertEqual(try parts(study.replacingOccurrences(of: "\n", with: "\r\n"), reply).rows, ["Word Reading", "今日 きょう", "は は"])
        // Code keeps its lines as they are, and a table after it is still a table.
        let code = "| not | a |\n|---|---|\nnote"
        for fence in ["```", "````", "~~~"] {
            let mixed = try parts("\(fence)\n\(code)\n\(fence)\n\n\(study)", reply)
            XCTAssertEqual(mixed.text.first, code, fence)
            XCTAssertEqual(mixed.rows, lesson.rows, fence)
        }
        XCTAssertEqual(try parts("```x``` is code.\n\n\(study)", reply).rows, lesson.rows, "code within a line opens no block")
        // A model can get stuck on a row of dashes. Fitting it must not hold up the card.
        let started = ProcessInfo.processInfo.systemUptime
        _ = try parts("| a |\n|" + String(repeating: "-", count: 20_000) + "x", reply)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2)
    }

    func testOptionalSampleMediaRequiresEveryVideoCompanion() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        func samples() -> BundledMedia { BundledMedia(directory: folder) }
        XCTAssertNil(samples().audio)
        XCTAssertNil(samples().video)
        let audio = folder.appendingPathComponent("Seiun Sample.mp3")
        try Data([1]).write(to: audio)
        XCTAssertEqual(samples().audio, audio)
        let files = ["mp4", "ja.srt", "translated.srt"].map { folder.appendingPathComponent("Seiun Sample." + $0) }
        for url in files {
            try Data().write(to: url)
            XCTAssertNil(samples().video)
            try Data([1]).write(to: url)
        }
        XCTAssertEqual(samples().video, files)
        try fm.removeItem(at: files[1])
        XCTAssertNil(samples().video)
    }

    @MainActor func testWelcomeVideoInstallsOnceWithBothTracksAndStaysDeleted() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["mp4", "ja.srt", "translated.srt"].map { folder.appendingPathComponent("Seiun Sample." + $0) }
        try await VideoTestClip.write(to: files[0], seconds: 6)
        try Self.subtitles.write(to: files[1], atomically: true, encoding: .utf8)
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        let bad = "1\n00:00:01,000 --> 00:00:03,000\nWrong timing."
        try bad.write(to: files[2], atomically: true, encoding: .utf8)
        await library.addWelcomeIfNeeded(files)
        XCTAssertTrue(library.movies.isEmpty)
        let translated = """
        1
        00:00:00,200 --> 00:00:02,800
        I like cats.

        2
        00:00:03,400 --> 00:00:05,600
        I'm going to school.
        """
        try translated.write(to: files[2], atomically: true, encoding: .utf8)
        await library.addWelcomeIfNeeded(files)
        await library.addWelcomeIfNeeded(files)
        XCTAssertEqual(library.movies.map(\.title), ["Welcome to Seiun"])
        XCTAssertNil(library.requestedPlayback)
        XCTAssertTrue(library.pendingSubtitleOffers.isEmpty)
        let movie = try XCTUnwrap(library.movies.first)
        XCTAssertEqual(library.state(for: movie).duration.value, 6, accuracy: 0.2)
        let track = try XCTUnwrap(library.track(for: movie))
        let lines = try await library.translatedLines(for: movie, track: track)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[track.cues[0].id], "I like cats.")
        library.remove(movie)
        let reopened = VideoLibraryStore(directory: library.root)
        await reopened.addWelcomeIfNeeded(files)
        XCTAssertTrue(reopened.movies.isEmpty)
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        let upgrade = VideoLibraryStore(directory: folder.appendingPathComponent("Upgrade"))
        let previous = await upgrade.importURLs(files)
        XCTAssertEqual(previous?.id, movie.id)
        upgrade.update(movie.id) { $0.position = upgrade.stamp(1.5) }
        await upgrade.addWelcomeIfNeeded(files)
        XCTAssertEqual(upgrade.movies.map(\.title), ["Welcome to Seiun"])
        XCTAssertEqual(upgrade.state(for: movie).position.value, 1.5)
    }

    @MainActor func testBundledIntroResumesMovingAfterPausedSubtitleSkips() async throws {
        guard let files = BundledMedia.samples.video else {
            throw XCTSkip("The optional welcome video is missing from this build.")
        }
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        await library.addWelcomeIfNeeded(files)
        let movie = try XCTUnwrap(library.movies.first)
        let url = try library.resolve(movie)
        let reader = await VideoPlaybackController.movieReader(url, id: movie.id)
        XCTAssertEqual(reader, .welcome)
        let other = await VideoPlaybackController.movieReader(url, id: "different-movie")
        XCTAssertNotEqual(other, .welcome)
        let cues = try XCTUnwrap(library.track(for: movie)).cues
        let target = try XCTUnwrap(cues.dropFirst(3).first).start
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }
        let playback = VideoPlaybackController()
        playback.draw(in: surface)
        playback.open(movie, store: library)
        defer { playback.close() }
        try await Self.wait(15, "welcome video playback") {
            playback.isPlaying && playback.time > cues[0].start && playback.displayedPictures > 2
        }
        playback.pause()
        for cue in cues.dropFirst().prefix(3) {
            playback.adjacentCue(1)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertFalse(playback.intendsToPlay)
            XCTAssertEqual(playback.time, cue.start, accuracy: 0.3)
        }
        let pictures = playback.displayedPictures
        playback.play()
        try await Self.wait(10, "moving pictures beyond the paused seek target") {
            playback.isPlaying && playback.time > target + 0.5 && playback.time < target + 4 &&
                playback.displayedPictures > pictures + 5
        }
        XCTAssertNil(playback.error)
    }

    func testAnUnknownVideoDurationDoesNotTurnAnInterruptionIntoCompletion() {
        for duration in [0.0, -1, .nan, .infinity] {
            XCTAssertFalse(VideoOutputProgress.isAtEnd(time: 12.35, duration: duration))
        }
        XCTAssertFalse(VideoOutputProgress.isAtEnd(time: 12.35, duration: 60))
        XCTAssertTrue(VideoOutputProgress.isAtEnd(time: 59.25, duration: 60))
        XCTAssertFalse(VideoOutputProgress.isAtEnd(time: .infinity, duration: 60))
    }

    func testWakeOutputDetectsAudioAdvancingWithoutPictures() {
        var wake = VideoWakeOutput(canRetry: true)
        for second in 0...5 {
            XCTAssertEqual(wake.sample(monitoring: true, frames: 1, buffers: second * 20,
                                       position: 90 + Double(second), at: Double(second),
                                       frameRate: 24, silent: false), .waiting)
        }
        XCTAssertEqual(wake.sample(monitoring: true, frames: 1, buffers: 120, position: 96,
                                   at: 6, frameRate: 24, silent: false), .stalled(position: 90))

        // A last-minute picture restarts the deadline at the new position.
        wake = VideoWakeOutput(canRetry: false)
        for second in 0...10 {
            XCTAssertEqual(wake.sample(monitoring: true, frames: second < 5 ? 1 : 2, buffers: second * 20,
                                       position: 90 + Double(second), at: Double(second),
                                       frameRate: 24, silent: false), .waiting)
        }
        XCTAssertEqual(wake.sample(monitoring: true, frames: 2, buffers: 220, position: 101,
                                   at: 11, frameRate: 24, silent: false), .stalled(position: 95))
        XCTAssertFalse(wake.canRetry)
    }

    func testWakeOutputIgnoresInterruptionsAndNonMotionMedia() {
        for (rate, silent) in [(0.0, false), (1.0, false), (24.0, true)] {
            var wake = VideoWakeOutput(canRetry: true)
            for second in 0...6 {
                let action = wake.sample(monitoring: true, frames: 0, buffers: silent ? 0 : second * 10,
                                         position: 20, at: Double(second), frameRate: rate, silent: silent)
                XCTAssertEqual(action, second == 6 && !silent ? .unmonitored : .waiting)
            }
        }
        var wake = VideoWakeOutput(canRetry: true)
        // A pause, seek or inactive scene breaks the observation interval.
        for second in 0...10 {
            XCTAssertEqual(wake.sample(monitoring: second != 5, frames: 1, buffers: second * 10,
                                       position: 10, at: Double(second), frameRate: 30, silent: false), .waiting)
        }
        XCTAssertEqual(wake.sample(monitoring: true, frames: 1, buffers: 200, position: 10,
                                   at: 30, frameRate: 30, silent: false), .waiting)
        XCTAssertEqual(wake.sample(monitoring: true, frames: 31, buffers: 210, position: 11,
                                   at: 31, frameRate: 30, silent: false), .recovered)
    }

    func testMovingClockCannotSaveUnwatchedProgressWhileBothOutputsStall() {
        var output = VideoOutputProgress()
        XCTAssertEqual(output.sample(frames: 0, buffers: 0, at: 0), .advance)
        XCTAssertEqual(output.sample(frames: 1, buffers: 0, at: 5), .advance)
        XCTAssertEqual(output.sample(frames: 80, buffers: 40, at: 10), .advance)
        XCTAssertEqual(output.sample(frames: 80, buffers: 40, at: 10.1), .advance)
        XCTAssertEqual(output.sample(frames: 80, buffers: 40, at: 10.45), .hold)
        XCTAssertEqual(output.sample(frames: 80, buffers: 50, at: 12), .advance)
        XCTAssertEqual(output.sample(frames: 95, buffers: 50, at: 14), .advance)
        XCTAssertEqual(output.sample(frames: 95, buffers: 50, at: 16.4), .hold)
        XCTAssertEqual(output.sample(frames: 95, buffers: 50, at: 16.6), .stalled)
        output = VideoOutputProgress()
        XCTAssertEqual(output.sample(frames: 95, buffers: 50, at: 90), .advance)
    }

    /// Exercise the shipped H.264/AAC stream. A changing clock and play button do not prove
    /// that a frame reached the renderer or that an audio buffer reached the output.
    @MainActor func testSamplePauseAndPlayKeepsOutputAndPosition() async throws {
        try await exerciseSample(lookup: false)
    }

    @MainActor func testSampleOutputsPictureAndSoundAfterRepeatedWordLookups() async throws {
        try await exerciseSample(lookup: true)
    }

    @MainActor private func exerciseSample(lookup opensDictionary: Bool) async throws {
        guard let files = BundledMedia.samples.video else { throw XCTSkip("No sample video in this build.") }
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        await library.addWelcomeIfNeeded(files)
        let movie = try XCTUnwrap(library.movies.first)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }
        let playback = VideoPlaybackController()
        playback.draw(in: surface)
        playback.open(movie, store: library)
        defer { playback.close() }
        func audio() -> UInt64 { playback.player.media?.statistics.playedAudioBuffers ?? 0 }
        func report(_ phase: String) {
            print("Sample \(phase) clock=\(playback.time) frames=\(playback.displayedPictures) audio=\(audio()) decoded=\(playback.decodedAudioBlocks) state=\(playback.player.state.rawValue) size=\(playback.videoSize)")
        }
        defer { report("final") }
        try await Self.wait(15, "sample to start") {
            playback.isPlaying && playback.time > 0.8 && playback.displayedPictures > 2 && playback.decodedAudioBlocks > 0
        }
        let session = playback.playbackSessionID
        let geometry = playback.videoSize
        let initialAudio = audio(), initialTime = playback.time
        for delay in [800, 2000, 80, 500, 1200, 150, 1800, 350] {
            report(opensDictionary ? "tap" : "pause")
            let lookup: VideoPopupResume?
            if opensDictionary {
                lookup = try XCTUnwrap(VideoPopupResume(pausing: playback))
            } else {
                playback.toggle()
                lookup = nil
            }
            let stopped = playback.time
            try await Task.sleep(for: .milliseconds(delay))
            XCTAssertEqual(playback.time, stopped, accuracy: 0.1)
            XCTAssertEqual(playback.videoSize, geometry)
            let frames = playback.displayedPictures
            let buffers = audio()
            let blocks = playback.decodedAudioBlocks
            if let lookup { lookup.resume(playback) } else { playback.toggle() }
            var showedOpening = false
            try await Self.wait(5, "both video and audio after a \(delay) ms pause") {
                showedOpening = showedOpening || playback.isOpening
                return playback.isPlaying && playback.time > stopped + 0.65
                    && playback.displayedPictures >= frames + 8
                    && playback.decodedAudioBlocks > blocks
                    && audio() > buffers
            }
            XCTAssertFalse(showedOpening, "Resume must not reopen a playing file")
            XCTAssertLessThan(playback.time, stopped + 2.5)
            XCTAssertEqual(playback.playbackSessionID, session)
            XCTAssertTrue(playback.player.drawable as? UIView === surface)
            XCTAssertEqual(playback.videoSize, geometry)
            XCTAssertNil(playback.error)
        }
        // The intro contains 48 kHz AAC with 1024 samples per access unit. Checking
        // for a single new buffer missed the output falling seconds behind on iPad.
        let elapsed = playback.time - initialTime
        let delivered = Double(audio()) - Double(initialAudio)
        XCTAssertGreaterThan(delivered, elapsed * 48_000 / 1024 * 0.75)
        let start = playback.time
        let displayed = playback.displayedPictures
        try await Self.wait(7, "continuous picture and sound after repeated pauses") {
            playback.time >= start + 3 && playback.displayedPictures >= displayed + 55
                && Double(audio()) > Double(initialAudio) + delivered + 90
        }
        XCTAssertEqual(playback.playbackSessionID, session)
    }

    @MainActor func testPausedSubtitleStepsKeepCloselySpacedBoundariesWithDelay() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video: URL
        if let path = ProcessInfo.processInfo.environment["HOSHI_VIDEO_PLAYBACK_DIRECTORY"],
           let real = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path),
                includingPropertiesForKeys: nil).filter({ $0.pathExtension == "mp4" }).sorted(by: { $0.path < $1.path }).first {
            video = real
        } else {
            video = folder.appendingPathComponent("Short.mp4")
            try await VideoTestClip.write(to: video, seconds: 6)
        }
        let japanese = folder.appendingPathComponent("Short.srt")
        try """
        1
        00:00:01,000 --> 00:00:01,200
        一

        2
        00:00:01,250 --> 00:00:01,600
        二

        3
        00:00:02,000 --> 00:00:02,500
        三
        """.write(to: japanese, atomically: true, encoding: .utf8)
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        let added = await library.importURLs([video, japanese])
        let movie = try XCTUnwrap(added)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }
        let playback = VideoPlaybackController()
        playback.draw(in: surface)
        playback.open(movie, store: library)
        defer { playback.close() }
        try await Self.wait(15, "the first video frames") { playback.isPlaying && playback.time > 0.2 && playback.track != nil }
        playback.pause()
        for delay in [0.25, -0.25] {
            playback.setDelay(delay)
            playback.seek(0.6 + delay)
            for (direction, start) in [(1, 1.0), (1, 1.25), (-1, 1.0), (1, 1.25), (1, 2.0)] {
                playback.adjacentCue(direction)
                XCTAssertEqual(playback.time, start + delay, accuracy: 0.025)
                XCTAssertFalse(playback.intendsToPlay)
            }
            playback.seek(1.16 + delay)
            playback.adjacentCue(1)
            XCTAssertEqual(playback.time, 1.25 + delay, accuracy: 0.025)
            XCTAssertFalse(playback.intendsToPlay)
        }
    }

    @MainActor func testAddedVideoPlaysWithItsSubtitlesAndKeepsItsPlace() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let video = source.appendingPathComponent("Test Clip.mp4")
        try await VideoTestClip.write(to: video, seconds: 8)
        let subtitle = source.appendingPathComponent("Test Clip.srt")
        try Self.subtitles.write(to: subtitle, atomically: true, encoding: .utf8)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "video-tests-\(UUID().uuidString)"))
        let root = folder.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = VideoLibraryStore(directory: root, defaults: defaults)
        let added = await library.importURLs([video, subtitle], openForPlayback: true)
        XCTAssertNil(library.error)
        let movie = try XCTUnwrap(library.movies.first)
        XCTAssertEqual(added?.id, movie.id)
        XCTAssertEqual(movie.title, "Test Clip")
        XCTAssertFalse(movie.isExternal, "A plain add keeps its own copy.")
        XCTAssertNotNil(movie.subtitleFile, "The subtitle file chosen with the video belongs to it.")
        XCTAssertEqual(library.requestedPlayback?.movie.id, movie.id, "The video just added is the one to open.")
        XCTAssertEqual(try library.track(for: movie)?.cues.map(\.text), ["猫が好きです。", "－ 学校(がっこう)へ行く"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.appendingPathComponent("Test Clip.mp4").path),
                      "Adding a video never moves or deletes the file it came from.")

        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow), "The hosted app has a window to draw into.")
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }

        let playback = VideoPlaybackController()
        playback.draw(in: surface)
        playback.open(movie, store: library)
        defer { playback.close() }
        try await Self.wait(60, "playback to start") { playback.isPlaying && playback.time > 0.6 }
        XCTAssertNil(playback.error)
        XCTAssertEqual(playback.duration, 8, accuracy: 1)
        XCTAssertEqual(playback.track?.cues.count, 2)
        try await Self.wait(20, "the first line to be on screen") { playback.activeCues.first?.text == "猫が好きです。" || playback.time > 2.8 }
        XCTAssertLessThan(playback.time, 2.8, "The first line was reached while it was being spoken.")

        playback.pause()
        XCTAssertFalse(playback.intendsToPlay)
        let paused = playback.time
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(playback.time, paused, accuracy: 0.15, "A paused video does not move on.")

        playback.seek(4.2)
        try await Self.wait(30, "the seek to land") { abs(playback.time - 4.2) < 0.7 && !playback.isOpening }
        XCTAssertFalse(playback.intendsToPlay, "Seeking while paused stays paused.")
        XCTAssertEqual(playback.activeCues.first?.text, "－ 学校(がっこう)へ行く")

        playback.setDelay(1.5)
        XCTAssertEqual(playback.activeCues.first?.text, "猫が好きです。", "A positive delay shows each line later.")
        playback.setSpeed(1.25)
        playback.close()
        // Wait for the final episode write before removing the fixture directory.
        _ = try await playback.videoStudy.episodes.storageBytes()
        let state = library.state(for: movie)
        XCTAssertEqual(state.position.value, 4.2, accuracy: 0.7)
        XCTAssertEqual(state.delay.value, 1.5)
        XCTAssertEqual(state.speed.value, 1.25)

        let reopened = VideoLibraryStore(directory: root, defaults: defaults)
        XCTAssertEqual(reopened.movies.map(\.id), [movie.id])
        XCTAssertEqual(reopened.state(for: movie).delay.value, 1.5)
        XCTAssertEqual(reopened.writer, library.writer, "One device keeps one identity for its saved choices.")

        reopened.remove(movie)
        XCTAssertTrue(reopened.movies.isEmpty)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Media").path)) ?? [], [],
                       "Removing a video deletes the copy the app made.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path), "The file it was added from is not touched.")
        XCTAssertEqual(reopened.state(for: movie).delay.value, 1.5, "Its place and settings wait for it to be added again.")
    }

    /// A phone-sized surface must not downsample the decoder input. Require actual VLC
    /// output and clock progress after the seek, rather than the scrubber's optimistic time.
    @MainActor func testUltraHDVideoRendersAndSeeksAtSourceResolution() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("UHD.mp4")
        try await VideoTestClip.write(to: video, seconds: 6, width: 3840, height: 2160)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "uhd-tests-\(UUID().uuidString)"))
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"), defaults: defaults)
        let added = await library.importURLs([video])
        let movie = try XCTUnwrap(added)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }
        let playback = VideoPlaybackController()
        playback.draw(in: surface)
        playback.open(movie, store: library)
        defer { playback.close() }
        try await Self.wait(15, "4K playback to start") {
            playback.hasVideo && playback.isPlaying && playback.time > 0.5 && playback.displayedPictures >= 2
        }
        XCTAssertGreaterThan(playback.decodedPictures, 0)
        XCTAssertEqual(playback.videoSize, CGSize(width: 3840, height: 2160))
        let frame = await playback.scanCurrentFrame()
        XCTAssertEqual(frame, .picture(.full), "A lit frame should fill the encoded image.")
        playback.pause()
        playback.seek(3)
        playback.play()
        try await Self.wait(15, "4K playback to advance beyond the requested time") {
            playback.isPlaying && playback.time > 3.3 && playback.hasVideo
        }
        XCTAssertNil(playback.error)
        XCTAssertEqual(playback.videoSize, CGSize(width: 3840, height: 2160))
        playback.pause()
        XCTAssertGreaterThan(library.state(for: movie).position.value, 3)
    }

    @MainActor func testEditedMovieKeepsItsClockThroughCutsAndBackwardSeek() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("source.mp4")
        try await VideoTestClip.write(to: video, seconds: 4)
        let single = await VideoPlaybackController.movieReader(video)
        XCTAssertEqual(single, .standard)
        // Non-keyframe cuts require separate time mappings in the passthrough export.
        let asset = AVURLAsset(url: video)
        let composition = AVMutableComposition()
        let range = CMTimeRange(start: CMTime(value: 1, timescale: 2), duration: CMTime(value: 2, timescale: 1))
        for index in 0..<5 {
            try await composition.insertTimeRange(range, of: asset, at: CMTime(value: Int64(2 * index), timescale: 1))
        }
        let edited = folder.appendingPathComponent("cuts.mp4")
        let export = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: edited, as: .mp4)
        let multiple = await VideoPlaybackController.movieReader(edited)
        XCTAssertEqual(multiple, .trimmed)
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        let added = await library.importURLs([edited])
        let movie = try XCTUnwrap(added)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }
        let playback = VideoPlaybackController()
        playback.draw(in: surface)
        playback.open(movie, store: library)
        defer { playback.close() }
        try await Self.wait(12, "edited movie to begin") { playback.isPlaying && playback.displayedPictures > 2 && playback.time > 0.1 }
        let started = ProcessInfo.processInfo.systemUptime
        let initial = playback.time
        try await Self.wait(8, "pictures beyond first cut") { playback.time > 2.5 && playback.displayedPictures > 24 }
        XCTAssertEqual(playback.time - initial, ProcessInfo.processInfo.systemUptime - started, accuracy: 0.8)
        let displayed = playback.displayedPictures
        playback.seek(0.5)
        try await Self.wait(10, "decoded frames after backward seek") {
            playback.time > 1 && playback.time < 2.5 && playback.displayedPictures > displayed + 5
        }
        XCTAssertNil(playback.error)
    }

    @MainActor func testUnreadableVideoReleasesAudioAndAllowsAnotherMovieToPlay() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let broken = folder.appendingPathComponent("Truncated.mp4")
        try Data([0, 0, 0, 32, 102, 116, 121, 112]).write(to: broken)
        let valid = folder.appendingPathComponent("Valid.mp4")
        try await VideoTestClip.write(to: valid, seconds: 2)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "error-tests-\(UUID().uuidString)"))
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"), defaults: defaults)
        let failedImport = await library.importURLs([broken])
        let validImport = await library.importURLs([valid])
        let playback = VideoPlaybackController()
        defer { playback.close() }
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }
        playback.draw(in: surface)
        playback.open(try XCTUnwrap(failedImport), store: library)
        try await Self.wait(10, "a truncated file to report a playback failure") { playback.error != nil }
        XCTAssertFalse(playback.isOpening)
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertFalse(LongFormAudioCoordinator.shared.isActive)
        playback.open(try XCTUnwrap(validImport), store: library)
        try await Self.wait(10, "the next file to start") { playback.isPlaying && playback.time > 0.2 }
        try await Self.wait(10, "the decoder to reach the end") { !playback.intendsToPlay }
        XCTAssertNil(playback.error)
        XCTAssertFalse(LongFormAudioCoordinator.shared.isActive)
        playback.play()
        try await Self.wait(10, "the same file to replay from the beginning") { playback.isPlaying && playback.time > 0.2 }
        XCTAssertNil(playback.error)
    }

    /// A video or subtitle file opened from Files goes to Video; books and manga do not.
    func testOpenedVideoAndSubtitleFilesBelongToVideoAndBooksDoNot() throws {
        for name in ["Episode 1.mkv", "clip.MP4", "film.mov", "a.webm", "Episode 1.ja.srt", "lines.ass", "lines.vtt"] {
            XCTAssertTrue(VideoOpenedFile.accepts(URL(fileURLWithPath: "/tmp/" + name)), name)
        }
        for name in ["novel.epub", "manga.cbz", "manga.zip", "deck.colpkg", "notes.txt", "scan.pdf", "cover.jpg", "episode.mp3", "noextension"] {
            XCTAssertFalse(VideoOpenedFile.accepts(URL(fileURLWithPath: "/tmp/" + name)), name)
        }
        // The app says so to the system, or Files never offers it for a video.
        let documents = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])
        let types = documents.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        for type in ["public.movie", "org.matroska.mkv", "org.subrip.srt", "org.idpf.epub-container"] {
            XCTAssertTrue(types.contains(type), "\(type) is missing from \(types)")
        }
        let video = try XCTUnwrap(documents.first { ($0["LSItemContentTypes"] as? [String])?.contains("public.movie") == true })
        XCTAssertEqual(video["LSHandlerRank"] as? String, "Alternate", "The app offers to open a video; it does not claim every video.")
        let zip = try XCTUnwrap(documents.first { ($0["LSItemContentTypes"] as? [String])?.contains("public.zip-archive") == true })
        XCTAssertEqual(zip["LSHandlerRank"] as? String, "Alternate", "Generic ZIP archives use Alternate rank.")
    }

    /// A tap looks up from the tapped character onward, without a reading written inline, and a
    /// speaker dash before the word is not taken for the text that precedes it.
    @MainActor func testSubtitleTapBuildsTheLookupFromTheTappedCharacter() throws {
        let line = "－ 学校(がっこう)へ行く"
        let offset = (line as NSString).range(of: "学").location
        let tap = try XCTUnwrap(VideoSubtitleTap(text: line, offset: offset, scanLength: 16))
        XCTAssertEqual(tap.query, "学校へ行く")
        XCTAssertEqual(tap.precedingText, "", "A speaker dash is not a word before this one.")
        XCTAssertEqual(tap.endOffset(matched: nil), offset + 1, "Without a match the tapped character alone is marked.")
        XCTAssertEqual(tap.endOffset(matched: "学校"), offset + 2, "A reading that follows the match is not part of it.")
        XCTAssertEqual(tap.endOffset(matched: "学校へ"), offset + ("学校(がっこう)へ" as NSString).length,
                       "A reading inside the match is marked with it, as the line is written.")

        let later = try XCTUnwrap(VideoSubtitleTap(text: "猫が好きです。", offset: 2, scanLength: 16))
        XCTAssertEqual(later.query, "好きです")
        XCTAssertFalse(later.precedingText.isEmpty, "The words before a tap tell a particle from a word start.")
        XCTAssertNil(VideoSubtitleTap(text: "猫が好きです。", offset: 99, scanLength: 16))
        XCTAssertNil(VideoSubtitleTap(text: "...", offset: 0, scanLength: 16), "Punctuation is nothing to look up.")
    }

    /// iOS can end a page's process at any time. The line on screen comes back by itself, even
    /// while a paused video offers no next one.
    @MainActor func testSubtitleReturnsAfterItsPageProcessEnds() async throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let host = UIHostingController(rootView: TappableSubtitle(text: "猫が好きです。", fontSize: 28, showFurigana: false, onTap: { _ in }))
        host.view.frame = CGRect(x: 0, y: 100, width: 320, height: 200)
        window.addSubview(host.view)
        defer { host.view.removeFromSuperview() }
        func page(in view: UIView) -> WKWebView? {
            view as? WKWebView ?? view.subviews.lazy.compactMap { page(in: $0) }.first
        }
        func waitForLine(_ what: String) async throws {
            var shown: String?
            for _ in 0..<200 where shown != "猫が好きです。" {
                try await Task.sleep(for: .milliseconds(50))
                shown = try? await page(in: host.view)?.evaluateJavaScript("document.getElementById('subtitle')?.innerText") as? String
            }
            XCTAssertEqual(shown, "猫が好きです。", what)
        }
        try await waitForLine("The line is shown")
        let web = try XCTUnwrap(page(in: host.view))
        let end = NSSelectorFromString("_killWebContentProcessAndResetState")
        try XCTSkipUnless(web.responds(to: end), "This WebKit has no test switch for ending the page process.")
        web.perform(end)
        try await waitForLine("The line comes back")
        XCTAssertTrue(page(in: host.view) === web)
    }

    @MainActor func testSubtitleLookupSurvivesReloadAndRejectsStaleAnswers() async throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        var tapped: SubtitleWordSelection?
        var backgroundTaps = 0
        func subtitle(selected: Bool) -> TappableSubtitle {
            TappableSubtitle(text: "猫 犬", fontSize: 28, showFurigana: false,
                             isLookupActive: selected, isSelectedCue: selected,
                             onBackgroundTap: { backgroundTaps += 1 }, onTap: { tapped = $0 })
        }
        let host = UIHostingController(rootView: subtitle(selected: true))
        host.view.frame = CGRect(x: 0, y: 100, width: 320, height: 200)
        window.addSubview(host.view)
        defer { host.view.removeFromSuperview() }
        func page(in view: UIView) -> WKWebView? {
            view as? WKWebView ?? view.subviews.lazy.compactMap { page(in: $0) }.first
        }
        try await Self.wait(5, "subtitle view") { page(in: host.view) != nil }
        let web = try XCTUnwrap(page(in: host.view))
        func waitForHighlight(_ word: String, reloading: Bool = false) async throws {
            if reloading {
                // Invoke the recovery path without killing any unrelated WebKit pages.
                _ = try await web.evaluateJavaScript("window.oldSubtitleDocument = true")
                web.navigationDelegate?.webViewWebContentProcessDidTerminate?(web)
            }
            for _ in 0..<200 {
                let marked = try? await web.evaluateJavaScript("""
                    (() => {
                        if (window.oldSubtitleDocument || !document.querySelector('[data-char="2"]')) return null;
                        const bases = [...document.querySelectorAll('[data-char].selected')];
                        if (document.querySelectorAll('#word-highlight span').length !== (bases.length ? 1 : 0)) return null;
                        return bases.map(b => b.textContent).join('');
                    })()
                    """) as? String
                if marked == word { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("Expected only \(word) to be highlighted after recovery: \(reloading)")
            throw CancellationError()
        }
        func tap(_ offset: Int) async throws -> SubtitleWordSelection {
            tapped = nil
            _ = try await web.evaluateJavaScript("document.querySelector('[data-char=\"\(offset)\"]').click()")
            try await Self.wait(3, "subtitle tap") { tapped != nil }
            return try XCTUnwrap(tapped)
        }

        try await waitForHighlight("")
        let cat = try await tap(0)
        let catMarked = await cat.highlight(cat.tap.endOffset(matched: "猫"))
        XCTAssertTrue(catMarked)
        let oldID = try await web.evaluateJavaScript("document.documentElement.dataset.subtitleId")
        let previous = try XCTUnwrap(oldID as? String)
        try await waitForHighlight("猫", reloading: true)
        // Deliver queued messages from the discarded document after recovery.
        // A real background tap on the new document drains the same message queue.
        tapped = nil
        let changed = try await web.callAsyncJavaScript("""
            const handlers = window.webkit.messageHandlers;
            handlers.lookup.postMessage({documentID: previous, request: 99, offset: 2, x: 1, y: 1, width: 20, height: 20});
            handlers.backgroundTap.postMessage({documentID: previous});
            handlers.size.postMessage({documentID: previous, width: 4000, height: 4000});
            root.click();
            return previous !== document.documentElement.dataset.subtitleId;
            """, arguments: ["previous": previous], in: nil, contentWorld: .page)
        XCTAssertEqual(changed as? Bool, true)
        try await Self.wait(3, "new subtitle background tap") { backgroundTaps > 0 }
        XCTAssertEqual(backgroundTaps, 1)
        XCTAssertNil(tapped, "A discarded page cannot open a new lookup")
        host.view.layoutIfNeeded()
        XCTAssertLessThan(web.bounds.height, 500)
        let restored = await cat.highlight(cat.tap.endOffset(matched: "猫"))
        XCTAssertTrue(restored, "Stale messages must not displace the restored selection")
        // This is the first tap in both documents. The two WebKit request IDs collide.
        let dog = try await tap(2)
        let stale = await cat.highlight(cat.tap.endOffset(matched: "猫"))
        XCTAssertFalse(stale)
        try await waitForHighlight("", reloading: true)
        let dogMarked = await dog.highlight(dog.tap.endOffset(matched: "犬"))
        XCTAssertTrue(dogMarked, "An answer pending during recovery must use the fresh document")
        try await waitForHighlight("犬")
        host.rootView = subtitle(selected: false)
        try await waitForHighlight("")
        let late = await dog.highlight(dog.tap.endOffset(matched: "犬"))
        XCTAssertFalse(late)
        try await waitForHighlight("", reloading: true)
    }

    /// Video shares the idle timer with transcription and reading so pausing video cannot dim the screen under them.
    @MainActor func testVideoIdleTimerSharesOwnershipWithScreenAwake() {
        ScreenAwake.reset()
        defer { ScreenAwake.reset() }
        ScreenAwake.set(.transcription, true)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        VideoPlayerChrome.idleDisabled(true)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        VideoPlayerChrome.idleDisabled(false)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled, "Releasing video must keep the screen awake while transcription runs.")
        ScreenAwake.set(.transcription, false)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    /// Video coordinates audio ownership through LongFormAudioCoordinator with podcasts and audiobooks.
    @MainActor func testVideoCoordinatesAudioOwnershipWithOtherPlayers() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let video = source.appendingPathComponent("Handoff.mp4")
        try await VideoTestClip.write(to: video, seconds: 4)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "video-audio-tests-\(UUID().uuidString)"))
        let root = folder.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = VideoLibraryStore(directory: root, defaults: defaults)
        let imported = await library.importURLs([video])
        let movie = try XCTUnwrap(imported)

        let otherOwner = UUID()
        var otherPaused = false
        LongFormAudioCoordinator.shared.begin(owner: otherOwner) { otherPaused = true }
        defer { LongFormAudioCoordinator.shared.end(owner: otherOwner) }

        let playback = VideoPlaybackController()
        defer { playback.close() }
        // Paused open (such as foreground recovery) must not interrupt active audio elsewhere or hold the screen awake.
        ScreenAwake.reset()
        defer { ScreenAwake.reset() }
        playback.open(movie, store: library, autoplay: false)
        XCTAssertFalse(otherPaused, "Opening a video paused must not pause an active podcast or audiobook.")
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "Opening a video paused must not disable the idle timer.")

        playback.open(movie, store: library, autoplay: true)
        XCTAssertTrue(otherPaused, "Opening a video pauses any active podcast or audiobook.")
        XCTAssertTrue(LongFormAudioCoordinator.shared.isActive)

        let incomingOwner = UUID()
        defer { LongFormAudioCoordinator.shared.end(owner: incomingOwner) }
        LongFormAudioCoordinator.shared.begin(owner: incomingOwner) {}
        XCTAssertFalse(playback.intendsToPlay, "Another audio source taking over pauses the video.")

        playback.close()
        LongFormAudioCoordinator.shared.end(owner: incomingOwner)
        XCTAssertFalse(LongFormAudioCoordinator.shared.isActive)
    }

    /// Make an export-only fixture with measurable audio. Never send it to a player.
    @nonobjc static func exportMovie(in folder: URL) async throws -> URL {
        try await handoffMedia(in: folder, seconds: 12, exportSignal: true).movie
    }

    /// Playback tests always get silent AAC, even on a host using system audio.
    private static func handoffMedia(in folder: URL, seconds: Int = 30,
                                     animateBrightness: Bool = false, keyframeIntervalSeconds: Int = 1,
                                     exportSignal: Bool = false) async throws -> (recording: URL, movie: URL) {
        let recording = folder.appendingPathComponent("Recording.m4a")
        let output = try AVAudioFile(forWriting: recording, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 96_000
        ])
        let second = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 48_000))
        second.frameLength = second.frameCapacity
        let channels = try XCTUnwrap(second.floatChannelData)
        for index in 0..<Int(second.format.channelCount) {
            channels[index].update(repeating: 0, count: Int(second.frameLength))
            if exportSignal {
                for i in 0..<Int(second.frameLength) {
                    channels[index][i] = 0.03 * sin(Float(i) * .pi / 48)
                }
            }
        }
        for _ in 0...seconds { try output.write(from: second) }
        output.close()

        let source = folder.appendingPathComponent("Picture.mp4")
        let movie = folder.appendingPathComponent("Movie.mp4")
        try await VideoTestClip.write(to: source, seconds: seconds, animateBrightness: animateBrightness,
                                      keyframeIntervalSeconds: keyframeIntervalSeconds)
        let composition = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: Double(seconds), preferredTimescale: 600))
        for (url, kind) in [(source, AVMediaType.video), (recording, .audio)] {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: kind)
            let track = try XCTUnwrap(composition.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid))
            try track.insertTimeRange(range, of: XCTUnwrap(tracks.first), at: .zero)
        }
        let export = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: movie, as: .mp4)
        return (recording, movie)
    }

    @MainActor func testPodcastAndVideoHandoffRejectsStaleLookupAndInterruptionResumes() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let media = try await Self.handoffMedia(in: folder)
        let recordings = LocalPodcastLibrary(root: folder.appendingPathComponent("Recordings"))
        let recording = try await recordings.importAudio(from: media.recording)
        let podcast = PodcastPlayback(store: recordings)
        let movies = VideoLibraryStore(directory: folder.appendingPathComponent("Movies"))
        let imported = await movies.importURLs([media.movie])
        let movie = try XCTUnwrap(imported)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        let video = VideoPlaybackController()
        defer {
            video.close()
            podcast.stop()
            surface.removeFromSuperview()
        }
        video.draw(in: surface)

        func requireVideoOutput(_ phase: String) async throws {
            let time = video.time, frames = video.displayedPictures, buffers = video.playedAudioBuffers
            let position = podcast.position
            try await Self.wait(12, phase) {
                video.isPlaying && video.hasVideo && video.time > time + 0.65
                    && video.displayedPictures >= frames + 8 && video.playedAudioBuffers >= buffers + 12
            }
            XCTAssertFalse(podcast.playing, phase)
            // AVPlayer can deliver its last 200 ms observer tick after pause().
            XCTAssertEqual(podcast.position, position, accuracy: 0.4, phase)
            XCTAssertTrue(LongFormAudioCoordinator.shared.isActive, phase)
            XCTAssertNil(video.error, phase)
        }

        func requirePodcastOutput(_ phase: String) async throws {
            let time = video.time, position = podcast.position
            try await Self.wait(10, phase) {
                podcast.playing && podcast.position > position + 0.65 && video.player.state == .paused
            }
            XCTAssertFalse(video.intendsToPlay, phase)
            XCTAssertEqual(video.time, time, accuracy: 0.1, phase)
            XCTAssertTrue(LongFormAudioCoordinator.shared.isActive, phase)
            XCTAssertNil(podcast.error, phase)
        }

        video.open(movie, store: movies)
        try await requireVideoOutput("Opening video with sound")
        podcast.playOriginal(recording.episode, from: 2)
        try await requirePodcastOutput("Recording takes over from playing video")
        video.play()
        try await requireVideoOutput("Video takes over from playing recording")

        let lookup = try XCTUnwrap(VideoPopupResume(pausing: video))
        podcast.toggle()
        lookup.resume(video)
        try await requirePodcastOutput("Closing the old dictionary leaves the recording in control")

        let session = AVAudioSession.sharedInstance()
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: session,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        try await Self.wait(5, "The call pauses the recording and releases ownership") {
            !podcast.playing && !LongFormAudioCoordinator.shared.isActive
        }
        video.play()
        try await requireVideoOutput("Video explicitly started during the interruption")
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: session,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                       AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        try await requireVideoOutput("An interrupted recording cannot displace the new video owner")
    }

    @MainActor func testStudyPauseSlowsPollingAndResumesAtFullSpeedOnSeekAndPlay() async throws {
        // A silent clip cannot reproduce the MP4 clock resetting to zero on
        // resume after a settled seek. Prefer a local video with sound in CI.
        var source: URL?
        #if targetEnvironment(simulator)
        if let path = ProcessInfo.processInfo.environment["HOSHI_VIDEO_PLAYBACK_DIRECTORY"], !path.isEmpty {
            source = try FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            ).filter {
                $0.pathExtension.lowercased() == "mp4" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }.min { $0.lastPathComponent < $1.lastPathComponent }
        }
        #endif
        let (playback, _, _) = try await playing(seconds: 30, source: source)
        let session = playback.playbackSessionID
        XCTAssertEqual(playback.pollingInterval, 0.1)
        playback.pauseForStudy()
        try await Self.wait(5, "settled study pause") {
            playback.pollingInterval == 1 && playback.player.state == .paused && playback.hasVideo
        }
        let paused = playback.time
        let diagnostic = playback.lastDiagnosticTick
        try await Task.sleep(for: .milliseconds(6200))
        XCTAssertEqual(playback.lastDiagnosticTick, diagnostic, "A quiet pause does not send playback heartbeats.")
        XCTAssertEqual(playback.time, paused)

        let target = playback.duration / 3
        playback.seek(target)
        XCTAssertEqual(playback.pollingInterval, 0.1)
        try await Self.wait(5, "seek to land and return to a quiet pause") {
            playback.pollingInterval == 1 && abs(playback.time - target) < 0.8
        }
        let frames = playback.displayedPictures, buffers = playback.playedAudioBuffers
        playback.play()
        XCTAssertEqual(playback.pollingInterval, 0.1)
        try await Self.wait(5, "pictures, sound and clock after resuming") {
            XCTAssertGreaterThanOrEqual(playback.time, target - 0.8)
            return playback.time > target + 0.35 && playback.displayedPictures > frames
                && (source == nil || playback.playedAudioBuffers > buffers)
        }
        XCTAssertEqual(playback.playbackSessionID, session, "Resuming must keep the live decoder.")
        let initial = try XCTUnwrap(playback.player.drawable as? UIView)
        #if SEIUN_MAC_BUILD
        playback.translationWindowCommandsEnabled = true
        XCTAssertTrue(playback.allowsTranslationWindowControls)
        #endif
        playback.suspendForBackground()
        XCTAssertNil(playback.pollingInterval)
        #if SEIUN_MAC_BUILD
        XCTAssertFalse(playback.allowsTranslationWindowControls)
        XCTAssertTrue(playback.translationWindowCommandsEnabled, "Reading shortcuts stay available")
        let hiddenTime = playback.time
        playback.seek(hiddenTime + 5)
        playback.play()
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertEqual(playback.time, hiddenTime)
        #endif
        playback.restoreAfterBackground()
        _ = try replaceSurface(initial, for: playback)
        try await Self.wait(15, "paused foreground preview") { playback.pollingInterval == 1 && playback.hasVideo }
        #if SEIUN_MAC_BUILD
        XCTAssertTrue(playback.allowsTranslationWindowControls)
        XCTAssertFalse(playback.intendsToPlay, "Making the movie visible must not start it")
        playback.translationWindowCommandsEnabled = false
        XCTAssertFalse(playback.allowsTranslationWindowControls)
        #endif
        playback.close()
        XCTAssertNil(playback.pollingInterval)
    }

    @MainActor func testSubtitleResetRestoresAutomaticLandscapeInsetAfterReopening() async throws {
        let (playback, movie, library) = try await playing(seconds: 30)
        playback.pauseForStudy()
        try await Self.wait(5, "settled pause") { playback.pollingInterval == 1 }
        let space = VideoCaptionSpace(size: CGSize(width: 1210, height: 814), expandedPad: true, corner: 32)
        func inset() -> CGFloat {
            space.inset(playback.subtitleInset, adjusted: playback.subtitleInsetAdjusted)
        }
        XCTAssertEqual(inset(), 2)
        playback.setDelay(0.3)
        playback.setZoom(1.2)
        playback.setFontSize(40)
        playback.setSubtitleOpacity(0.8)
        playback.setFurigana(false)
        playback.setSubtitleInset(MovieState.defaultSubtitleInset)
        XCTAssertEqual(inset(), 4, "An explicit 4 pt adjustment overrides landscape placement")
        var changes = 0
        library.onChange = { changes += 1 }
        playback.resetSubtitleAppearance()
        XCTAssertEqual(inset(), 2)
        XCTAssertEqual(changes, 1, "Reset must not publish partially reset settings")
        playback.close()

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "video-tests-\(UUID().uuidString)"))
        let reopened = VideoLibraryStore(directory: library.root, defaults: defaults)
        playback.open(movie, store: reopened, autoplay: false)
        XCTAssertFalse(playback.subtitleInsetAdjusted)
        XCTAssertEqual(inset(), 2)
        XCTAssertTrue(playback.showFurigana)
        XCTAssertEqual(playback.fontSize, 28)
        XCTAssertEqual(playback.subtitleOpacity, 0.58)
        XCTAssertEqual(playback.delay, 0.3)
        XCTAssertEqual(playback.zoom, 1.2)
        playback.setSubtitleInset(MovieState.defaultSubtitleInset)
        playback.close()
        let explicit = VideoLibraryStore(directory: library.root, defaults: defaults)
        playback.open(movie, store: explicit, autoplay: false)
        XCTAssertTrue(playback.subtitleInsetAdjusted)
        XCTAssertEqual(inset(), 4, "A later manual choice must still survive reopening")
    }

    @MainActor func testSliderPreviewSavesOnceAndSurvivesAnInterruptedDrag() async throws {
        let (playback, movie, library) = try await playing(seconds: 30)
        playback.pauseForStudy()
        try await Self.wait(5, "settled pause") { playback.pollingInterval == 1 }
        let index = library.root.appendingPathComponent("library.json")
        let before = try Data(contentsOf: index)
        var changes = 0
        library.onChange = { changes += 1 }
        playback.sliderEditingChanged(true)
        for height in 0...160 { playback.setSubtitleInset(Double(height)) }
        XCTAssertEqual(playback.subtitleInset, 160)
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(try Data(contentsOf: index), before)
        playback.sliderEditingChanged(false)
        playback.sliderEditingChanged(false)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(library.state(for: movie).subtitleInset?.value, 160)

        // A discrete accessibility adjustment can arrive without editing callbacks.
        playback.setFontSize(37)
        XCTAssertEqual(changes, 2)
        playback.sliderEditingChanged(true)
        playback.setZoom(1.1)
        playback.setZoom(1.4)
        playback.suspendForBackground()
        XCTAssertEqual(changes, 3)
        playback.sliderEditingChanged(true)
        playback.setSubtitleOpacity(0.8)
        playback.close()
        XCTAssertEqual(changes, 4)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "video-tests-\(UUID().uuidString)"))
        let stored = VideoLibraryStore(directory: library.root, defaults: defaults).state(for: movie)
        XCTAssertEqual(stored.subtitleInset?.value, 160)
        XCTAssertEqual(stored.fontSize.value, 37)
        XCTAssertEqual(stored.zoom?.value, 1.4)
        XCTAssertEqual(stored.subtitleOpacity?.value, 0.8)
    }

    func testResumeWaitsForPlayDispatchDuringAudioActivation() {
        for study in [false, true] {
            var request = VideoResumeRequest(started: 0, studyPause: study)
            XCTAssertEqual(request.observe(playing: true, paused: false, at: 0.2), .waitForOutput)
            XCTAssertEqual(request.observe(playing: false, paused: true, at: 0.6), .waitForOutput)
            request.playSentAt = 1
            XCTAssertEqual(request.observe(playing: true, paused: false, at: 1.02), .waitForOutput)
            XCTAssertEqual(request.observe(playing: true, paused: false, at: 1.2), .confirmed)
        }
        var expired = VideoResumeRequest(started: 0, studyPause: false)
        XCTAssertEqual(expired.observe(playing: true, paused: false, at: 3), .stalled)
    }

    #if SEIUN_MAC_BUILD
    func testSavedLessonHoldNeverDisplacesAUserSeekOrSendsAPausedPreview() {
        var preview = VideoPausedPreview()
        preview.holdForPlayback(at: 21_000)
        XCTAssertFalse(preview.awaitingDispatch)
        XCTAssertNil(preview.takeForPreview())
        XCTAssertEqual(preview.takeForPlay(), 21_000)
        XCTAssertNil(preview.takeForPlay())

        preview.seek(to: 12_000, wantsPlayback: false, resume: nil, hasAudio: true, paused: true)
        preview.holdForPlayback(at: 21_000)
        XCTAssertEqual(preview.takeForPreview(), 12_000)
        XCTAssertEqual(preview.takeForPlay(), 12_000)
        preview.holdForPlayback(at: 21_000)
        preview.seek(to: 28_000, wantsPlayback: false, resume: nil, hasAudio: true, paused: true)
        var request: VideoResumeRequest? = VideoResumeRequest(started: 0, studyPause: true, playSentAt: 0)
        request?.previewTarget = preview.takeForPlay()
        preview.interruptPlay(&request, stillPaused: true)
        XCTAssertNil(preview.takeForPreview())
        XCTAssertEqual(preview.takeForPlay(), 28_000)
        XCTAssertNil(preview.takeForPlay())
    }

    @MainActor func testPlayAfterLongSavedLessonPauseKeepsMovieAndSoundMoving() async throws {
        let folder = try Self.folder()
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        let fixture = try await Self.handoffMedia(in: folder, seconds: 40, animateBrightness: true,
                                                  keyframeIntervalSeconds: 2)
        let imported = await library.importURLs([fixture.movie])
        let playback = try await play(XCTUnwrap(imported), in: library)
        let decoder = playback.player, session = playback.playbackSessionID, surface = playback.videoSurfaceID
        try await Self.wait(8, "seekable movie with both outputs") {
            decoder.isSeekable && playback.duration > 35 && playback.hasVideo &&
                playback.playedAudioBuffers > 4 && playback.displayedPictures > 4
        }
        let probe = SyntheticMotionProbe()
        let readPixels = try probe.canReadPixels(in: decoder)
        playback.translationWindowCommandsEnabled = true
        playback.pauseForStudy()
        try await Self.wait(5, "first study pause") { decoder.state == .paused }
        playback.playSubtitle(SubtitleCue(start: 20, end: 24, text: "橋", ordinal: 0))
        try await Self.wait(8, "moving saved replay") {
            playback.settledSeekRevision != nil && playback.isPlaying && playback.time >= 22
        }
        let revision = try XCTUnwrap(playback.settledSeekRevision)
        let originalClass: AnyClass = try XCTUnwrap(object_getClass(decoder))
        ReplayCommandsPlayer.targets = []
        object_setClass(decoder, ReplayCommandsPlayer.self)
        defer { object_setClass(decoder, originalClass) }
        if readPixels { _ = try XCTUnwrap(probe.gray(in: decoder), "Saved replay lost its picture") }
        playback.pauseSavedLesson()
        let held = playback.time
        playback.translationWindowCommandsEnabled = false
        try await Task.sleep(for: .seconds(12))
        XCTAssertEqual(playback.time, held)
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertEqual(decoder.state, .paused)
        XCTAssertTrue(ReplayCommandsPlayer.targets.isEmpty, "Pausing must leave the current frame alone")
        if readPixels { _ = try XCTUnwrap(probe.gray(in: decoder), "The paused frame disappeared") }
        playback.toggle()
        XCTAssertEqual(ReplayCommandsPlayer.targets, [PlaybackSeek.milliseconds(held)])
        // The broken path advanced a single frame and then stalled after 2.5 s.
        for interval in 1...2 {
            var motion = SyntheticMotionInterval(readPixels: readPixels, after: max(playback.time + 0.75, held + Double(interval) * 1.7),
                frames: playback.displayedPictures, audio: playback.playedAudioBuffers)
            var nextSample = 0.0
            try await Self.wait(6, "sustained output after saved replay, interval \(interval)") {
                let now = ProcessInfo.processInfo.systemUptime
                guard now >= nextSample else { return false }
                nextSample = now + 0.2
                return motion.advanced(time: playback.time, displayed: playback.displayedPictures,
                    buffers: playback.playedAudioBuffers, gray: readPixels ? probe.gray(in: decoder) : nil)
                    && playback.isPlaying
            }
            if readPixels { print("Saved replay interval \(interval), \(motion.changes) rendered changes") }
            XCTAssertNil(playback.error)
            XCTAssertEqual(playback.time, Double(decoder.time.intValue) / 1000, accuracy: 1)
            XCTAssertEqual(playback.playbackSessionID, session)
            XCTAssertEqual(playback.videoSurfaceID, surface)
            XCTAssertTrue(playback.player === decoder)
            XCTAssertEqual(playback.settledSeekRevision, revision)
        }
        // VLC can take longer than 150 ms to acknowledge Play. Its bounded
        // command retry may only repeat that same held position.
        XCTAssertLessThanOrEqual(ReplayCommandsPlayer.targets.count, 2)
        XCTAssertTrue(ReplayCommandsPlayer.targets.allSatisfy { $0 == PlaybackSeek.milliseconds(held) })
    }
    #endif

    func testPausedPreviewOnlyRepositionsTheNextExplicitPlay() {
        var preview = VideoPausedPreview()
        XCTAssertNil(preview.takeForPlay())
        preview.seek(to: 1000, wantsPlayback: false, resume: nil, hasAudio: true)
        var handoff = VideoResumeRequest(started: 0, studyPause: false)
        preview.seek(to: 6000, wantsPlayback: true, resume: handoff, hasAudio: true)
        XCTAssertEqual(preview.takeForPlay(), 6000, "A newer seek wins during audio activation")
        XCTAssertNil(preview.takeForPlay())
        preview.seek(to: 7000, wantsPlayback: false, resume: nil, hasAudio: false)
        XCTAssertNil(preview.takeForPlay())
        preview.seek(to: 8000, wantsPlayback: false, resume: nil, hasAudio: true)
        handoff.playSentAt = 1
        preview.seek(to: 9000, wantsPlayback: true, resume: handoff, hasAudio: true)
        XCTAssertNil(preview.takeForPlay(), "Playing seeks supersede previews without repeating the seek")
        preview.seek(to: 10000, wantsPlayback: true, resume: nil, hasAudio: true)
        XCTAssertNil(preview.takeForPlay())
        preview.seek(to: 0, wantsPlayback: false, resume: nil, hasAudio: true)
        XCTAssertEqual(preview.takeForPlay(), 0)
    }

    func testInterruptedPlayRetainsOnlyAnUnstartedPreview() {
        for study in [true, false] {
            for paused in [true, false] {
                var preview = VideoPausedPreview()
                preview.seek(to: 31_020, wantsPlayback: false, resume: nil, hasAudio: true, paused: true)
                XCTAssertTrue(preview.awaitingDispatch)
                var request: VideoResumeRequest? = VideoResumeRequest(started: 0, studyPause: study, playSentAt: 0)
                request?.previewTarget = preview.takeForPlay()
                preview.interruptPlay(&request, stillPaused: paused)
                XCTAssertFalse(preview.awaitingDispatch)
                XCTAssertNil(preview.takeForPreview(), "A queued preview cannot fire again after Play then Pause")
                XCTAssertNil(request)
                XCTAssertEqual(preview.takeForPlay(), paused ? 31_020 : nil)
                XCTAssertNil(preview.takeForPlay())
            }
        }
        var preview = VideoPausedPreview()
        var request: VideoResumeRequest? = VideoResumeRequest(started: 0, studyPause: false)
        preview.seek(to: 0, wantsPlayback: true, resume: request, hasAudio: true)
        preview.interruptPlay(&request, stillPaused: false)
        XCTAssertEqual(preview.takeForPlay(), 0, "Pause before audio activation must leave the original preview alone")
        request = VideoResumeRequest(started: 0, studyPause: true, playSentAt: 0)
        request?.previewTarget = 5000
        preview.seek(to: 9000, wantsPlayback: false, resume: nil, hasAudio: true)
        preview.interruptPlay(&request, stillPaused: true)
        XCTAssertEqual(preview.takeForPlay(), 9000)
        preview.seek(to: 200, wantsPlayback: false, resume: nil, hasAudio: true, paused: true)
        preview.seek(to: 400, wantsPlayback: false, resume: nil, hasAudio: true, paused: true)
        XCTAssertEqual(preview.takeForPreview(), 400)
        XCTAssertNil(preview.takeForPreview())
        XCTAssertEqual(preview.takeForPlay(), 400)
        preview.seek(to: 600, wantsPlayback: false, resume: nil, hasAudio: true, paused: true)
        preview.discardSeek(&request)
        XCTAssertFalse(preview.awaitingDispatch)
        XCTAssertNil(preview.takeForPreview())
    }

    func testSeekTimeoutAndReplacementClearPreviewRetry() {
        var preview = VideoPausedPreview()
        preview.seek(to: 31_020, wantsPlayback: false, resume: nil, hasAudio: true)
        var request: VideoResumeRequest? = VideoResumeRequest(started: 14.95, studyPause: true, playSentAt: 14.95)
        request?.previewTarget = preview.takeForPlay()
        let seek = PlaybackSeek(target: 31.02, startedAt: 0, sourceClock: 3)
        XCTAssertEqual(request?.observe(playing: false, paused: true, at: 15.04), .waitForOutput)
        XCTAssertEqual(seek.sample(3, at: 15.04), .timedOut)
        preview.discardSeek(&request)
        XCTAssertEqual(request?.observe(playing: false, paused: true, at: 15.14), .retryPlay(preview: nil))
        preview.interruptPlay(&request, stillPaused: true)
        XCTAssertNil(preview.takeForPlay())
        preview.seek(to: 2000, wantsPlayback: false, resume: nil, hasAudio: true)
        preview.discardSeek(&request)
        XCTAssertNil(preview.takeForPlay())
    }

    func testMissedPlayRetriesThePairedPreviewSeekOnlyOnce() {
        var preview = VideoPausedPreview()
        preview.seek(to: 31_020, wantsPlayback: false, resume: nil, hasAudio: true)
        var study = VideoResumeRequest(started: 0, studyPause: true, playSentAt: 0)
        study.previewTarget = preview.takeForPlay()
        XCTAssertNil(preview.takeForPlay())
        XCTAssertEqual(study.observe(playing: false, paused: true, at: 0.2), .retryPlay(preview: 31_020))
        XCTAssertEqual(study.observe(playing: false, paused: true, at: 0.3), .waitForOutput)
        XCTAssertEqual(study.observe(playing: true, paused: false, at: 0.4), .confirmed)
    }

    func testSubtitleSizeStaysWithinCurrentBuildRange() {
        #if SEIUN_MAC_BUILD
        let maximum = 96.0
        #else
        let maximum = 46.0
        #endif
        XCTAssertEqual(VideoSubtitleSize.range, 18...maximum)
        XCTAssertEqual(VideoSubtitleSize.displayed(96), maximum)
        XCTAssertEqual(VideoSubtitleSize.displayed(500), maximum)
        XCTAssertEqual(VideoSubtitleSize.displayed(-1), 18)
        XCTAssertEqual(VideoSubtitleSize.displayed(37), 37)
        XCTAssertEqual(VideoSubtitleSize.displayed(.nan), 28)
    }

    func testStudyResumeRetriesOneMissedPlayOnlyWhileStillPaused() {
        var study = VideoResumeRequest(started: 0, studyPause: true, playSentAt: 0)
        XCTAssertEqual(study.observe(playing: true, paused: false, at: 0.02), .waitForOutput)
        XCTAssertEqual(study.observe(playing: false, paused: true, at: 0.08), .waitForOutput)
        XCTAssertEqual(study.observe(playing: false, paused: false, at: 0.16), .waitForOutput)
        XCTAssertEqual(study.observe(playing: false, paused: true, at: 0.2), .retryPlay(preview: nil))
        XCTAssertEqual(study.observe(playing: false, paused: true, at: 0.3), .waitForOutput)
        XCTAssertEqual(study.observe(playing: true, paused: false, at: 0.4), .confirmed)
        var handoff = VideoResumeRequest(started: 0, studyPause: false, playSentAt: 0)
        XCTAssertEqual(handoff.observe(playing: false, paused: true, at: 0.5), .waitForOutput)
        XCTAssertEqual(handoff.observe(playing: false, paused: true, at: 3), .stalled)
    }

    @MainActor func testStudyDuringCallCancelsAutomaticResumeAndFastTogglesKeepPlaying() async throws {
        let (playback, _, _) = try await playing(seconds: 45, source: Self.localMovie)
        let session = playback.playbackSessionID
        let before = playback.displayedPictures
        for _ in 0..<10 {
            playback.toggle()
            playback.toggle()
        }
        try await Self.wait(5, "immediate pause/play toggles to resume the same movie") {
            playback.isPlaying && playback.displayedPictures > before + 5
        }
        XCTAssertEqual(playback.playbackSessionID, session)
        // An interruption takes precedence even during the retry window.
        playback.toggle()
        playback.toggle()
        let center = NotificationCenter.default
        center.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        XCTAssertFalse(playback.intendsToPlay)
        let revision = playback.pauseRevision
        XCTAssertNil(VideoPopupResume(pausing: playback))
        XCTAssertEqual(playback.pauseRevision, revision)
        center.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                       AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertFalse(playback.player.isPlaying)
    }

    @MainActor func testVideoPopupDismissalRespectsHeadphoneRemovalAndInterruptions() async throws {
        let (playback, _, _) = try await playing(seconds: 30, source: Self.localMovie)
        let normal = try XCTUnwrap(VideoPopupResume(pausing: playback))
        XCTAssertFalse(playback.intendsToPlay)
        normal.resume(playback)
        XCTAssertTrue(playback.intendsToPlay, "Closing a popup normally resumes the video.")

        let unplugged = try XCTUnwrap(VideoPopupResume(pausing: playback))
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        unplugged.resume(playback)
        XCTAssertFalse(playback.intendsToPlay, "Closing a popup must not resume through the speaker after headphones disconnect.")

        playback.play()
        let interrupted = try XCTUnwrap(VideoPopupResume(pausing: playback))
        for type in [AVAudioSession.InterruptionType.began, .ended] {
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
        }
        interrupted.resume(playback)
        XCTAssertFalse(playback.intendsToPlay, "A popup must not override a call that interrupted playback.")
    }

    @MainActor func testVideoPausesWhenHeadphonesAreRemovedAndResumesOnlyAfterAnInterruptionThatStoppedIt() async throws {
        let (playback, _, _) = try await playing(seconds: 60, source: Self.localMovie)
        func interrupt(_ type: AVAudioSession.InterruptionType, _ options: AVAudioSession.InterruptionOptions = []) async throws {
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue, AVAudioSessionInterruptionOptionKey: options.rawValue])
            try await Task.sleep(for: .milliseconds(300))
        }
        func changeRoute(_ reason: AVAudioSession.RouteChangeReason) async throws {
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
            try await Task.sleep(for: .milliseconds(300))
        }

        try await changeRoute(.newDeviceAvailable)
        XCTAssertTrue(playback.intendsToPlay, "Connecting headphones does not pause.")
        try await changeRoute(.oldDeviceUnavailable)
        XCTAssertFalse(playback.intendsToPlay, "Removing headphones pauses instead of moving to the speaker.")
        XCTAssertFalse(LongFormAudioCoordinator.shared.isActive)
        try await interrupt(.ended, .shouldResume)
        XCTAssertFalse(playback.intendsToPlay, "No interruption stopped it, so none resumes it.")

        playback.play()
        try await Self.wait(10, "playback to continue") { playback.isPlaying }
        try await interrupt(.began)
        XCTAssertFalse(playback.intendsToPlay)
        try await interrupt(.ended, .shouldResume)
        XCTAssertTrue(playback.intendsToPlay, "It continues when the system says so.")
        let resumed = playback.time
        try await Self.wait(10, "the clock to move on after the call") { playback.isPlaying && playback.time > resumed + 0.3 }

        try await interrupt(.began)
        try await interrupt(.ended)
        XCTAssertFalse(playback.intendsToPlay, "The system did not ask for it to continue.")
        try await interrupt(.ended, .shouldResume)
        XCTAssertFalse(playback.intendsToPlay, "One interruption resumes at most once.")

        try await interrupt(.began)
        try await interrupt(.ended, .shouldResume)
        XCTAssertFalse(playback.intendsToPlay, "A video that was paused before the call stays paused.")

        playback.play()
        try await interrupt(.began)
        playback.pause()
        try await interrupt(.ended, .shouldResume)
        XCTAssertFalse(playback.intendsToPlay, "A pause chosen during the call holds.")

        playback.play()
        try await interrupt(.began)
        let podcast = UUID()
        LongFormAudioCoordinator.shared.begin(owner: podcast) {}
        try await interrupt(.ended, .shouldResume)
        XCTAssertFalse(playback.intendsToPlay, "Audio started meanwhile is not cut off.")
        LongFormAudioCoordinator.shared.end(owner: podcast)
    }

    /// Leaving the app replaces the decoder, which must not turn "finished" into "stopped just before the end".
    @MainActor func testFinishedVideoStartsOverOnTheFirstPlayAfterLeavingTheApp() async throws {
        let (playback, movie, library) = try await playing(seconds: 6)
        try await Self.wait(15, "the end") { !playback.intendsToPlay }
        XCTAssertNil(playback.error)
        let state = try XCTUnwrap(library.states[movie.id])
        let saved = try XCTUnwrap(VideoProgress.saved(state))
        XCTAssertGreaterThan(saved.durationMs, 5_000)
        XCTAssertEqual(saved.positionMs, saved.durationMs)
        XCTAssertEqual(VideoProgress.resumeTime(state), 0)
        for round in 1...2 {
            let ended = playback.time
            XCTAssertGreaterThan(ended, 3)
            playback.suspendForBackground()
            playback.restoreAfterBackground()
            XCTAssertEqual(playback.time, ended, "The place shown does not jump by itself.")
            // Let the preview of the last frame settle in one round and press at once in the other.
            if round == 2 { try await Task.sleep(for: .seconds(3)) }
            playback.play()
            try await Self.wait(15, "round \(round) to play from the start") { playback.isPlaying && playback.time > 0.3 }
            XCTAssertLessThan(playback.time, 2, "round \(round)")
            try await Self.wait(15, "round \(round) to reach the end again") { !playback.intendsToPlay }
        }

        // A place chosen after coming back is kept.
        playback.suspendForBackground()
        playback.restoreAfterBackground()
        playback.seek(2)
        playback.play()
        try await Self.wait(15, "playback to start") { playback.isPlaying }
        XCTAssertGreaterThan(playback.time, 1.5)
        XCTAssertNil(playback.error)
    }

    /// Direct UIKit test hosts must mirror VideoSurface.id(videoSurfaceID) on recovery.
    /// Without a new drawable VLC can fail to allocate H.264 output buffers.
    @MainActor private func replaceSurface(_ previous: UIView, for playback: VideoPlaybackController) throws -> UIView {
        let window = try XCTUnwrap(previous.window)
        let view = VLCVideoContainer(frame: previous.frame)
        previous.removeFromSuperview()
        window.addSubview(view)
        addTeardownBlock { @MainActor in view.removeFromSuperview() }
        playback.draw(in: view, surfaceID: playback.videoSurfaceID)
        return view
    }

    /// Seeking back from the end starts VLC at once. A pause before it reports that must reach it,
    /// or it plays on, unseen by the player.
    @MainActor func testPauseRightAfterReplayingFromTheEndStopsTheDecoder() async throws {
        let (playback, _, _) = try await playing(seconds: 3)
        for round in 1...6 {
            try await Self.wait(20, "round \(round) to reach the end") { !playback.intendsToPlay && playback.player.state == .stopped }
            XCTAssertNil(playback.error, "round \(round)")
            XCTAssertEqual(playback.time, playback.duration, accuracy: 0.05, "round \(round) should finish naturally")
            let surface = playback.videoSurfaceID
            let decoder = playback.player
            // No main-actor yield between these inputs. Inspect the commands
            // before the first poll, then let the actual decoder render.
            ReplayCommandsPlayer.commands = []
            let previousClass: AnyClass = try XCTUnwrap(object_getClass(decoder))
            object_setClass(decoder, ReplayCommandsPlayer.self)
            playback.seek(0.5)
            playback.play()
            playback.pause()
            object_setClass(decoder, previousClass)
            XCTAssertEqual(ReplayCommandsPlayer.commands, ["play"], "Hold Pause until the decoder starts")
            XCTAssertEqual(surface, playback.videoSurfaceID, "ordinary replay should keep the drawable")
            XCTAssertFalse(playback.intendsToPlay)
            // Report whether the next restart failed to begin, ran through
            // a pause, or reached Pause without a picture.
            var states: [String] = []
            do {
                try await Self.wait(15, "round \(round) to show the paused picture") {
                    let decoder = playback.player
                    let state = "\(decoder.state.rawValue) playing=\(decoder.isPlaying) picture=\(decoder.hasVideoOut) attached=\(decoder.drawable != nil) polling=\(playback.pollingInterval != nil) settled=\(playback.settledSeekRevision != nil)"
                    if states.last != state && states.count < 24 { states.append(state) }
                    return decoder.state == .paused && playback.hasVideo
                }
            } catch {
                print("Replay round \(round) states \(states), clock \(playback.player.time.intValue), error \(playback.error ?? "none")")
                throw error
            }
            let place = playback.player.time.intValue
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertFalse(playback.player.isPlaying, "round \(round)")
            // VLC may still settle on the frame it shows, but 600 ms must not have played.
            XCTAssertEqual(Double(playback.player.time.intValue), Double(place), accuracy: 200, "round \(round)")
            XCTAssertNil(playback.error)
            playback.play()
            try await Self.wait(15, "round \(round) to play on") { playback.isPlaying }
        }
    }

    /// At 2×, the last tenth of a second is shorter than a single poll interval.
    @MainActor func testSeekingToTheEndWhilePlayingCanReplayFromZero() async throws {
        let (playback, movie, library) = try await playing(seconds: 10)
        try await Self.wait(5, "duration and seekable picture") {
            playback.duration > 9 && playback.player.isSeekable && playback.hasVideo
        }
        playback.setSpeed(2)
        playback.seek(playback.duration)
        try await Self.wait(6, "end after a last-frame seek") {
            !playback.intendsToPlay && playback.player.state == .stopped
        }
        XCTAssertNil(playback.error)
        XCTAssertEqual(playback.time, playback.duration, accuracy: 0.05)
        XCTAssertEqual(library.state(for: movie).position.value, playback.duration, accuracy: 0.05)
        playback.play()
        XCTAssertEqual(playback.time, 0, accuracy: 0.05)
        try await Self.wait(5, "fresh picture from the start") { playback.isPlaying && playback.hasVideo }
        XCTAssertLessThan(playback.time, 3)
    }

    @MainActor func testUnexpectedLocalStopKeepsPositionUntilExplicitPlay() async throws {
        try await checkLocalInterruption(paused: false)
    }

    @MainActor func testUnexpectedStopDuringStudyKeepsPositionAcrossBackground() async throws {
        try await checkLocalInterruption(paused: true)
    }

    @MainActor private func checkLocalInterruption(paused: Bool) async throws {
        let (playback, movie, library) = try await playing(seconds: 30)
        var surface = try XCTUnwrap(playback.player.drawable as? UIView)
        playback.seek(12)
        try await Self.wait(8, "the middle of the movie") {
            playback.isPlaying && playback.settledSeekRevision != nil && playback.time > 12.3
        }
        let popup = paused ? try XCTUnwrap(VideoPopupResume(pausing: playback)) : nil
        if paused {
            try await Self.wait(5, "study pause") { playback.player.state == .paused }
        }
        let position = playback.time
        let session = playback.playbackSessionID
        playback.player.stop()
        try await Self.wait(7, "unexpected stop to settle") { playback.pollingInterval == nil }
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertFalse(LongFormAudioCoordinator.shared.isActive)
        XCTAssertEqual(playback.playbackSessionID, session, "No automatic restart")
        XCTAssertEqual(playback.time, position, accuracy: 0.5)
        XCTAssertEqual(library.state(for: movie).position.value, position, accuracy: 0.5)
        popup?.resume(playback)
        XCTAssertFalse(playback.intendsToPlay, "Dismissing an old popup must not restart the decoder")
        if paused {
            playback.suspendForBackground()
            playback.restoreAfterBackground()
            surface = try replaceSurface(surface, for: playback)
            XCTAssertFalse(playback.intendsToPlay)
        }
        playback.error = nil
        let previous = playback.videoSurfaceID
        playback.play()
        if previous != playback.videoSurfaceID { _ = try replaceSurface(surface, for: playback) }
        XCTAssertEqual(playback.time, position, accuracy: 0.5)
        try await Self.wait(8, "moving picture after explicit Play") {
            playback.isPlaying && playback.settledSeekRevision != nil && playback.displayedPictures > 4
        }
        XCTAssertEqual(playback.time, position, accuracy: 2)
        let frames = playback.displayedPictures
        try await Self.wait(4, "new frames after explicit Play") {
            playback.displayedPictures > frames + 3 && playback.time > position + 0.3
        }
        XCTAssertNil(playback.error)
    }

    @MainActor func testSeekAfterEarlyStopStartsOnlyOnePausedReplacement() async throws {
        let (playback, movie, library) = try await playing(seconds: 30)
        let oldPlayer = playback.player
        let oldSurface = try XCTUnwrap(oldPlayer.drawable as? UIView)
        oldPlayer.stop()
        try await Self.wait(7, "interrupted decoder to stop") { playback.pollingInterval == nil }
        XCTAssertNotNil(playback.error)
        playback.seek(14)
        let replacement = playback.player
        let session = playback.playbackSessionID
        XCTAssertFalse(replacement === oldPlayer)
        XCTAssertFalse(playback.intendsToPlay)
        playback.play()
        playback.pause()
        XCTAssertTrue(replacement === playback.player)
        XCTAssertEqual(session, playback.playbackSessionID)
        _ = try replaceSurface(oldSurface, for: playback)
        try await Self.wait(8, "paused frame at the new position") {
            playback.player.state == .paused && playback.hasVideo && playback.settledSeekRevision != nil
        }
        XCTAssertEqual(playback.time, 14, accuracy: 0.5)
        XCTAssertEqual(library.state(for: movie).position.value, 14, accuracy: 0.5)
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertNil(playback.error)
        playback.play()
        try await Self.wait(6, "continued playback on the same decoder") {
            playback.isPlaying && playback.time > 14.5 && playback.displayedPictures > 4
        }
        XCTAssertTrue(replacement === playback.player)
        XCTAssertEqual(session, playback.playbackSessionID)
    }

    @MainActor func testPlayDuringEarlyTeardownPreservesThePausedPosition() async throws {
        let (playback, _, _) = try await playing(seconds: 30)
        playback.seek(12)
        try await Self.wait(8, "settled position") { playback.settledSeekRevision != nil && playback.time > 12.2 }
        let popup = try XCTUnwrap(VideoPopupResume(pausing: playback))
        try await Self.wait(5, "pause") { playback.player.state == .paused }
        let old = playback.player
        let initial = try XCTUnwrap(old.drawable as? UIView)
        let time = playback.time
        object_setClass(old, StuckPlayer.self)
        popup.resume(playback)
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertTrue(playback.player === old)
        playback.play()
        object_setClass(old, VLCMediaPlayer.self)
        XCTAssertEqual(playback.time, time, accuracy: 0.05)
        XCTAssertFalse(playback.player === old)
        _ = try replaceSurface(initial, for: playback)
        try await Self.wait(8, "moving picture at the interrupted position") {
            playback.isPlaying && playback.settledSeekRevision != nil && playback.time > time + 0.2
                && playback.displayedPictures > 3
        }
        XCTAssertLessThan(playback.time, time + 3)
    }

    @MainActor func testRetiringMovieCannotStealOrDetachNewDrawable() async throws {
        let (playback, movie, library) = try await playing(seconds: 10)
        let first = try XCTUnwrap(playback.player.drawable as? UIView)
        let oldID = playback.videoSurfaceID
        playback.draw(in: first, surfaceID: oldID, movieID: movie.id)
        let url = library.root.appendingPathComponent("Second.mp4")
        try await VideoTestClip.write(to: url, seconds: 18, animateBrightness: true)
        let imported = await library.importURLs([url])
        let second = try XCTUnwrap(imported)
        XCTAssertNotEqual(movie.id, second.id)
        let next = VLCVideoContainer(frame: first.frame)
        let window = try XCTUnwrap(first.window)
        window.addSubview(next)
        defer { next.removeFromSuperview() }
        playback.draw(in: next, surfaceID: oldID, movieID: second.id)
        XCTAssertTrue(playback.player.drawable as? UIView === first)
        playback.open(second, store: library)
        let nextID = playback.videoSurfaceID
        XCTAssertNotEqual(nextID, oldID)
        XCTAssertNil(playback.player.drawable)
        playback.draw(in: next, surfaceID: nextID, movieID: second.id)
        // Both late callbacks from the old cover and an update that has read
        // the *new* surface revision must leave the second cover alone.
        playback.draw(in: first, surfaceID: oldID, movieID: movie.id)
        playback.draw(in: first, surfaceID: nextID, movieID: movie.id)
        VideoSurface.dismantleUIView(first, coordinator: playback)
        XCTAssertTrue(playback.player.drawable as? UIView === next)
        try await Self.wait(10, "second picture to move") { playback.isPlaying && playback.displayedPictures > 4 }
        XCTAssertTrue(playback.player.drawable as? UIView === next)
        playback.pause()
        VideoSurface.dismantleUIView(next, coordinator: playback)
        XCTAssertNil(playback.player.drawable)
    }

    @MainActor func testOldSurfaceIsRejectedWhenTheSameMovieReopens() async throws {
        let (playback, movie, library) = try await playing(seconds: 12)
        let original = try XCTUnwrap(playback.player.drawable as? UIView)
        let firstID = playback.videoSurfaceID
        playback.close()
        let nextID = playback.videoSurfaceID
        XCTAssertNotEqual(firstID, nextID)
        let next = VLCVideoContainer(frame: original.frame)
        try XCTUnwrap(original.window).addSubview(next)
        defer { next.removeFromSuperview() }
        playback.draw(in: next, surfaceID: nextID, movieID: movie.id)
        playback.open(movie, store: library)
        playback.draw(in: original, surfaceID: firstID, movieID: movie.id)
        VideoSurface.dismantleUIView(original, coordinator: playback)
        XCTAssertTrue(playback.player.drawable as? UIView === next)
        try await Self.wait(8, "new presentation to render") { playback.hasVideo && playback.displayedPictures > 4 }
        XCTAssertTrue(playback.player.drawable as? UIView === next)
    }

    @MainActor func testInactiveTimeDoesNotFailUnacknowledgedPlayOrOverridePause() async throws {
        let (playback, _, _) = try await playing(seconds: 30)
        playback.pauseForStudy()
        try await Self.wait(6, "settled study pause") { playback.player.state == .paused }
        let decoder = playback.player, session = playback.playbackSessionID
        object_setClass(decoder, IgnoredCommandsPlayer.self)
        defer { object_setClass(decoder, VLCMediaPlayer.self) }
        playback.play()
        playback.setVideoStudyActive(false)
        try await Task.sleep(for: .milliseconds(3400))
        XCTAssertNil(playback.error)
        XCTAssertTrue(playback.intendsToPlay)
        playback.setVideoStudyActive(true)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertNil(playback.error)
        XCTAssertTrue(playback.intendsToPlay)
        playback.pause()
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertEqual(playback.playbackSessionID, session)
    }

    @MainActor func testLostPlayAfterWakeReplacesOnlyStalledPreviewAtChosenPosition() async throws {
        let source = Self.localMovie
        let (playback, _, _) = try await playing(seconds: 30, source: source)
        let original = try XCTUnwrap(playback.player.drawable as? UIView)
        let target = playback.duration / 3
        playback.pause()
        playback.seek(target)
        playback.suspendForBackground()
        playback.restoreAfterBackground()
        let preview = try replaceSurface(original, for: playback)
        try await Self.wait(15, "settled foreground preview") {
            playback.player.state == .paused && playback.hasVideo && !playback.isOpening
                && playback.settledSeekRevision != nil
        }
        let decoder = playback.player, surface = playback.videoSurfaceID
        object_setClass(decoder, IgnoredCommandsPlayer.self)
        defer { object_setClass(decoder, VLCMediaPlayer.self) }
        playback.play()
        XCTAssertTrue(playback.player === decoder, "try the paused preview first")
        try await Self.wait(7, "one fresh decoder for a lost foreground Play") {
            playback.player !== decoder || playback.error != nil
        }
        XCTAssertNil(playback.error)
        XCTAssertNotEqual(playback.videoSurfaceID, surface)
        XCTAssertEqual(playback.time, target, accuracy: 1)
        guard playback.player !== decoder else { return XCTFail("Frozen decoder was retained") }
        let session = playback.playbackSessionID
        _ = try replaceSurface(preview, for: playback)
        try await Self.wait(15, "new pictures and audio at the selected position") {
            playback.isPlaying && playback.time > target + 0.5 && playback.displayedPictures > 5
                && (source == nil || playback.playedAudioBuffers > 5)
        }
        XCTAssertLessThan(playback.time, target + 5)
        XCTAssertEqual(playback.playbackSessionID, session)
        XCTAssertNil(playback.error)
    }

    @MainActor func testUnresponsivePlayNeverRestartsOrOverwritesThePendingSeek() async throws {
        let (playback, movie, library) = try await playing(seconds: 30)
        playback.pauseForStudy()
        try await Self.wait(6, "settled study pause") { playback.player.state == .paused }
        let decoder = playback.player, session = playback.playbackSessionID
        object_setClass(decoder, IgnoredCommandsPlayer.self)
        defer { object_setClass(decoder, VLCMediaPlayer.self) }
        playback.seek(18)
        playback.play()
        try await Self.wait(6, "user-controlled retry after lost Play") {
            playback.error != nil || playback.playbackSessionID != session
        }
        XCTAssertEqual(playback.playbackSessionID, session)
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertFalse(playback.hasVideo)
        XCTAssertNil(playback.pollingInterval)
        XCTAssertNotNil(playback.error)
        XCTAssertEqual(playback.time, 18, accuracy: 0.05)
        XCTAssertEqual(library.state(for: movie).position.value, 18, accuracy: 0.05)
        XCTAssertFalse(VideoFrameSource(playback).current(playback))
        XCTAssertFalse(LongFormAudioCoordinator.shared.isActive)
    }

    @MainActor func testPausedFrameTranslationExpiresEvenIfASeekReturnsToTheSameTime() async throws {
        let (playback, _, _) = try await playing(seconds: 15)
        playback.pauseForStudy()
        try await Self.wait(5, "pause") { playback.player.state == .paused }
        let first = VideoFrameSource(playback)
        XCTAssertTrue(first.current(playback))
        playback.seek(8)
        XCTAssertFalse(first.current(playback))
        let pending = VideoFrameSource(playback)
        XCTAssertFalse(pending.current(playback))
        try await Self.wait(5, "landed seek") { playback.settledSeekRevision != nil }
        XCTAssertFalse(pending.current(playback))
        playback.seek(first.time)
        try await Self.wait(5, "seek back") { playback.settledSeekRevision != nil }
        XCTAssertFalse(first.current(playback))
        XCTAssertTrue(VideoFrameSource(playback).current(playback))
        let stale = await first.capture(playback)
        XCTAssertNil(stale)
    }

    /// VLC can stop the paused preview by itself before reaching the end of the movie.
    @MainActor func testPlayKeepsThePlaceWhenThePausedPreviewStopsByItself() async throws {
        try await checkStoppedPreview(storage: .copy)
    }

    @MainActor func testPlayAfterForegroundUsesRestoredDecoderAndKeepsAudioAndPictureMoving() async throws {
        // The generated fallback has no sound. The real footage gate must advance both outputs.
        let source = Self.localMovie
        let (playback, _, _) = try await playing(seconds: 30, source: source)
        try await Self.wait(10, "first picture and audio") {
            playback.displayedPictures > 4 && (source == nil || playback.playedAudioBuffers > 4)
        }
        var surface = try XCTUnwrap(playback.player.drawable as? UIView)
        for settled in [true, false] {
            playback.pause()
            try await Self.wait(6, "paused before background") { playback.player.state == .paused }
            let place = playback.time
            playback.suspendForBackground()
            playback.restoreAfterBackground()
            surface = try replaceSurface(surface, for: playback)
            if settled {
                try await Self.wait(15, "visible foreground preview") {
                    playback.player.state == .paused && playback.hasVideo && !playback.isOpening
                        && playback.settledSeekRevision != nil
                }
            }
            let session = playback.playbackSessionID
            let decoder = playback.player
            let renderer = playback.videoSurfaceID
            let pictures = playback.displayedPictures
            let buffers = playback.playedAudioBuffers
            playback.play()
            XCTAssertEqual(playback.videoSurfaceID, renderer, "Play must not blank a recovered movie")
            XCTAssertTrue(playback.player === decoder, "A healthy foreground decoder should open only once")
            if settled { XCTAssertFalse(playback.isOpening) }
            guard playback.playbackSessionID == session else { return XCTFail("Second open on Play") }
            try await Self.wait(12, "resumed audio and picture") {
                playback.time > place + 0.6 && playback.isPlaying
                    && playback.displayedPictures > pictures + 5 && (source == nil || playback.playedAudioBuffers > buffers + 5)
            }
            XCTAssertEqual(playback.playbackSessionID, session)
            XCTAssertNil(playback.error)
        }
    }

    @MainActor func testRestoredExternalPreviewStopDoesNotReportDisconnect() async throws {
        try await checkStoppedPreview(storage: .external)
    }

    @MainActor private func checkStoppedPreview(storage: VideoStorage) async throws {
        let (playback, _, _) = try await playing(seconds: 60, storage: storage, source: Self.localMovie)
        let initial = try XCTUnwrap(playback.player.drawable as? UIView)
        let target = Self.localMovie == nil ? 20.0 : playback.duration / 3
        playback.seek(target)
        try await Self.wait(15, "the chosen place") { playback.isPlaying && playback.time > target + 0.3 && playback.time < target + 10 }
        playback.suspendForBackground()
        let place = playback.time
        playback.restoreAfterBackground()
        let preview = try replaceSurface(initial, for: playback)
        try await Self.wait(15, "the paused preview") { playback.player.state == .paused && playback.hasVideo }
        playback.player.stop()
        try await Self.wait(15, "the preview to stop") { !playback.hasVideo || playback.error != nil }
        XCTAssertNil(playback.error, "A healthy file can have an externally stopped preview")
        XCTAssertEqual(playback.time, place)
        playback.play()
        _ = try replaceSurface(preview, for: playback)
        try await Self.wait(15, "playback to start") { playback.isPlaying && playback.time > place + 0.3 && playback.displayedPictures >= 3 }
        XCTAssertGreaterThan(playback.time, place - 1)
    }

    /// VLC can leave the old player in `stopping` for good. Opening again must not wait for it for ever.
    @MainActor func testPlayStartsWhenTheOldPlayerNeverReportsThatItStopped() async throws {
        let (playback, _, _) = try await playing(seconds: 60, source: Self.localMovie)
        let initial = try XCTUnwrap(playback.player.drawable as? UIView)
        playback.suspendForBackground()
        playback.restoreAfterBackground()
        let preview = try replaceSurface(initial, for: playback)
        try await Self.wait(15, "the paused preview") { playback.player.state == .paused }
        let old = playback.player
        object_setClass(old, StuckPlayer.self)
        defer { object_setClass(old, VLCMediaPlayer.self) }
        playback.play()
        _ = try replaceSurface(preview, for: playback)
        try await Self.wait(10, "playback to start") { playback.isPlaying && playback.time > 0.3 && playback.displayedPictures >= 3 }
        XCTAssertFalse(playback.player === old)
    }

    @MainActor func testStuckTeardownRestartsAtTheRequestedPausedFrame() async throws {
        let (playback, _, _) = try await playing(seconds: 60)
        let old = playback.player
        object_setClass(old, StuckPlayer.self)
        defer { object_setClass(old, VLCMediaPlayer.self) }
        let oldSurface = try XCTUnwrap(old.drawable as? VLCVideoContainer)
        let window = try XCTUnwrap(oldSurface.window)
        let oldID = playback.videoSurfaceID
        playback.seek(22)
        try await Self.wait(8, "replace stalled teardown") { playback.player !== old }
        // Let the retired object finish so the decoder can start.
        object_setClass(old, VLCMediaPlayer.self)
        // Mirror VideoPlayerView's .id(videoSurfaceID). The new decoder must
        // render into a fresh surface instead of using the retiring drawable.
        XCTAssertNotEqual(playback.videoSurfaceID, oldID)
        let replacement = VLCVideoContainer(frame: oldSurface.frame)
        oldSurface.removeFromSuperview()
        window.addSubview(replacement)
        defer { replacement.removeFromSuperview() }
        playback.draw(in: replacement, surfaceID: playback.videoSurfaceID)
        playback.draw(in: oldSurface, surfaceID: oldID)
        XCTAssertTrue(playback.player.drawable as? UIView === replacement)
        let session = playback.playbackSessionID
        try await Self.wait(12, "paused preview at the selected position") {
            playback.player.state == .paused && !playback.isOpening && playback.hasVideo
                && abs(playback.time - 22) < 0.3 && abs(Double(playback.player.time.intValue) / 1000 - 22) < 0.8
        }
        XCTAssertFalse(playback.intendsToPlay)
        let frames = playback.displayedPictures
        playback.play()
        try await Self.wait(10, "resume from the selected frame") {
            playback.isPlaying && playback.time > 22.2 && playback.displayedPictures >= frames + 3
        }
        XCTAssertEqual(playback.playbackSessionID, session)
        XCTAssertTrue(playback.player.drawable as? UIView === replacement)
        XCTAssertNil(playback.error)
    }

    /// Nor may another app that wants to move or delete a movie on a drive.
    @MainActor func testADriveIsGivenBackWhenThePlayerNeverReportsThatItStopped() async throws {
        let (playback, movie, library) = try await playing(seconds: 60, storage: .external)
        let video = try library.resolve(movie), old = playback.player
        object_setClass(old, StuckPlayer.self)
        defer { object_setClass(old, VLCMediaPlayer.self) }
        let released = expectation(description: "The file may be deleted")
        Task.detached {
            NSFileCoordinator().coordinate(writingItemAt: video, options: .forDeleting, error: nil) { _ in released.fulfill() }
        }
        await fulfillment(of: [released], timeout: 10)
        XCTAssertFalse(playback.isPlaying)
    }

    /// A copied video whose file is missing for now is not given up: Play tries again.
    @MainActor func testPlayTriesAgainAfterACopiedVideoCouldNotBeOpened() async throws {
        let (playback, movie, library) = try await playing(seconds: 8)
        playback.close()
        library.update(movie.id) { $0.position = library.stamp(3) }
        let copy = try library.resolve(movie), aside = copy.appendingPathExtension("aside")
        try FileManager.default.moveItem(at: copy, to: aside)

        playback.open(movie, store: library)
        try await Self.wait(10, "the missing file to be reported") { playback.error != nil }
        XCTAssertFalse(playback.isOpening)
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertFalse(LongFormAudioCoordinator.shared.isActive)
        XCTAssertEqual(library.state(for: movie).position.value, 3, "The place is not lost.")
        playback.error = nil
        #if SEIUN_MAC_BUILD
        playback.translationWindowCommandsEnabled = true
        XCTAssertFalse(playback.canReplayStudySubtitle)
        #endif
        playback.play()
        try await Self.wait(10, "the file to be reported missing again") { playback.error != nil }
        XCTAssertFalse(playback.intendsToPlay)

        try FileManager.default.moveItem(at: aside, to: copy)
        playback.play()
        XCTAssertNil(playback.error)
        try await Self.wait(20, "playback to continue from its place") { playback.isPlaying && playback.time > 3.2 }
        XCTAssertLessThan(playback.time, 5)
        XCTAssertNil(playback.error)
        #if SEIUN_MAC_BUILD
        XCTAssertTrue(playback.canReplayStudySubtitle)
        #endif
    }

    /// Consumed files that arrived through Documents/Inbox are removed after import; files elsewhere stay untouched.
    func testOpenedVideoInboxCleanupRemovesOnlyInboxCopies() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        let external = root.appendingPathComponent("External", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let inboxClip = inbox.appendingPathComponent("episode.mkv")
        let externalClip = external.appendingPathComponent("episode.mkv")
        try Data([1, 2, 3]).write(to: inboxClip)
        try Data([1, 2, 3]).write(to: externalClip)

        VideoOpenedFile.removeInboxCopy(inboxClip, documentsDirectory: documents)
        VideoOpenedFile.removeInboxCopy(externalClip, documentsDirectory: documents)

        XCTAssertFalse(FileManager.default.fileExists(atPath: inboxClip.path), "Transient Inbox copies must be removed after import.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalClip.path), "Files outside Documents/Inbox must never be deleted.")
    }

    /// AirDrop leaves the only copy of a file in Documents/Inbox. A failed import must not delete it.
    @MainActor func testReceivedFileStaysInTheInboxUntilItsImportSucceeds() async throws {
        let fm = FileManager.default
        let folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let documents = folder.appendingPathComponent("Documents"), inbox = documents.appendingPathComponent("Inbox")
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let subtitle = inbox.appendingPathComponent("Episode.srt"), video = inbox.appendingPathComponent("Episode.mp4")
        try Self.subtitles.write(to: subtitle, atomically: true, encoding: .utf8)
        try Data([1, 2, 3]).write(to: video)
        let root = folder.appendingPathComponent("Library")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let library = VideoLibraryStore(directory: root)

        await library.openReceivedFile(subtitle, documentsDirectory: documents)
        XCTAssertNotNil(library.error, "There is no video for it yet.")
        XCTAssertTrue(fm.fileExists(atPath: subtitle.path))

        // The library cannot take the video: a file stands where its folder belongs.
        library.error = nil
        let media = root.appendingPathComponent("Media")
        try Data().write(to: media)
        await library.openReceivedFile(video, documentsDirectory: documents)
        XCTAssertNotNil(library.error)
        XCTAssertTrue(library.movies.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: video.path))

        library.error = nil
        try fm.removeItem(at: media)
        await library.openReceivedFile(video, documentsDirectory: documents)
        XCTAssertNil(library.error)
        let movie = try XCTUnwrap(library.movies.first)
        XCTAssertEqual(library.requestedPlayback?.movie.id, movie.id)
        XCTAssertFalse(fm.fileExists(atPath: video.path), "The library has its own copy now.")
        XCTAssertEqual(try Data(contentsOf: library.resolve(movie)), Data([1, 2, 3]))
        XCTAssertNotNil(movie.subtitleFile, "The subtitles that waited in the Inbox belong to it.")
        await library.openReceivedFile(subtitle, documentsDirectory: documents)
        XCTAssertNil(library.error)
        XCTAssertFalse(fm.fileExists(atPath: subtitle.path))
    }

    @MainActor func testMixedVideoSelectionIgnoresUnrelatedFilesAndKeepsTheChosenTrack() async throws {
        let files = FileManager.default, folder = try Self.folder()
        defer { try? files.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Episode.mp4")
        try await VideoTestClip.write(to: video, seconds: 6)
        let japanese = folder.appendingPathComponent("Renamed by provider.srt")
        try Self.subtitles.write(to: japanese, atomically: true, encoding: .utf8)
        let poster = folder.appendingPathComponent("poster.jpg")
        try Data([0xff, 0xd8, 0xff, 0xd9]).write(to: poster)
        let notes = folder.appendingPathComponent("notes.txt")
        try Data("Notes".utf8).write(to: notes)

        let root = folder.appendingPathComponent("Library")
        let library = VideoLibraryStore(directory: root)
        let result = await library.importURLs([poster, japanese, notes, video], openForPlayback: true)
        XCTAssertEqual(library.movies.map(\.title), ["Episode"])
        XCTAssertNil(library.error)
        let movie = try XCTUnwrap(result)
        XCTAssertEqual(library.requestedPlayback?.movie.id, movie.id)
        XCTAssertEqual(library.requestedPlayback?.movie.subtitleName, japanese.lastPathComponent)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.appendingPathComponent("Media").path).count, 1)
        let reopened = VideoLibraryStore(directory: root)
        XCTAssertEqual(reopened.movies.map(\.id), [movie.id])
        XCTAssertEqual(try reopened.track(for: movie)?.cues.count, 2)
    }

    @MainActor func testUnsupportedVideoSelectionCannotCreateCopiesOrDriveLinks() async throws {
        let files = FileManager.default, folder = try Self.folder()
        defer { try? files.removeItem(at: folder) }
        let notes = folder.appendingPathComponent("notes.txt")
        try Data("Notes".utf8).write(to: notes)
        for storage in [VideoStorage.copy, .external] {
            let library = VideoLibraryStore(directory: folder.appendingPathComponent(UUID().uuidString))
            let result = await library.importURLs([notes], openForPlayback: true, storage: storage)
            XCTAssertNil(result)
            XCTAssertNotNil(library.error)
            XCTAssertTrue(library.movies.isEmpty)
            XCTAssertTrue(library.states.isEmpty)
            XCTAssertNil(library.requestedPlayback)
            XCTAssertEqual(try Data(contentsOf: notes), Data("Notes".utf8))
        }
    }

    @MainActor func testBatchImportKeepsRenamedVideoCompanionsAndAddsStandaloneSubtitles() async throws {
        let files = FileManager.default, folder = try Self.folder()
        defer { try? files.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Library")
        let library = VideoLibraryStore(directory: root)
        let batch = folder.appendingPathComponent("Batch")
        try files.createDirectory(at: batch, withIntermediateDirectories: true)
        let original = folder.appendingPathComponent("Original.mp4")
        let other = folder.appendingPathComponent("01.mp4")
        let extra = folder.appendingPathComponent("Bonus.mp4")
        try Data([1]).write(to: original)
        try Data([2]).write(to: other)
        try Data([3]).write(to: extra)
        await library.importURLs([original, other, extra])
        XCTAssertNil(library.error)
        let renamed = batch.appendingPathComponent("01.mp4")
        try files.moveItem(at: original, to: renamed)
        let second = batch.appendingPathComponent("02.mp4")
        try Data([4]).write(to: second)
        let japanese = batch.appendingPathComponent("01.srt")
        let translation = batch.appendingPathComponent("01.translated.srt")
        let standalone = batch.appendingPathComponent("Bonus.srt")
        try Self.subtitles.write(to: japanese, atomically: true, encoding: .utf8)
        try "1\n00:00:00,200 --> 00:00:02,800\nCats\n".write(to: translation, atomically: true, encoding: .utf8)
        try "1\n00:00:00,100 --> 00:00:01,000\n別の話\n".write(to: standalone, atomically: true, encoding: .utf8)

        await library.importURLs([standalone, second, translation, renamed, japanese])
        XCTAssertNil(library.error)
        let reopened = VideoLibraryStore(directory: root)
        XCTAssertEqual(reopened.movies.count, 4)
        func movie(_ title: String) throws -> LocalMovie {
            try XCTUnwrap(reopened.movies.first { $0.title == title })
        }
        let selected = try movie("Original")
        let track = try XCTUnwrap(reopened.track(for: selected))
        let lines = try await reopened.translatedLines(for: selected, track: track)
        XCTAssertEqual(lines[track.cues[0].id], "Cats")
        let unrelated = try movie("01")
        XCTAssertNil(try reopened.track(for: unrelated))
        XCTAssertNil(try reopened.track(for: movie("02")))
        XCTAssertEqual(try reopened.track(for: movie("Bonus"))?.cues.first?.text, "別の話")

        // A second import must not leak translations onto a different movie
        // that already has Japanese subtitles with identical timestamps.
        try await reopened.attachSubtitle(japanese, to: unrelated.id)
        await reopened.importURLs([translation, second, renamed])
        XCTAssertNil(reopened.error)
        let otherTrack = try XCTUnwrap(reopened.track(for: unrelated))
        let otherLines = try await reopened.translatedLines(for: unrelated, track: otherTrack)
        XCTAssertTrue(otherLines.isEmpty)
    }

    @MainActor func testBatchImportWithAnotherShowNamedTheSameDoesNotReportFalseAmbiguity() async throws {
        let files = FileManager.default, folder = try Self.folder()
        defer { try? files.removeItem(at: folder) }
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        let other = folder.appendingPathComponent("01.mp4")
        try Data([1]).write(to: other)
        let imported = await library.importURLs([other])
        let existing = try XCTUnwrap(imported)
        let batch = folder.appendingPathComponent("Batch")
        try files.createDirectory(at: batch, withIntermediateDirectories: true)
        let first = batch.appendingPathComponent("01.mp4")
        let second = batch.appendingPathComponent("02.mp4")
        try Data([2]).write(to: first)
        try Data([3]).write(to: second)
        let japanese = batch.appendingPathComponent("01.srt")
        try Self.subtitles.write(to: japanese, atomically: true, encoding: .utf8)

        await library.importURLs([first, second, japanese])
        XCTAssertNil(library.error)
        XCTAssertNil(try library.track(for: existing))
        let selected = try XCTUnwrap(library.movies.first { $0.title == "01" && $0.id != existing.id })
        XCTAssertEqual(try library.track(for: selected)?.cues.count, 2)
    }

    @MainActor func testBatchImportKeepsSameNumberedEpisodesWithTheirOwnFolders() async throws {
        let files = FileManager.default, folder = try Self.folder()
        defer { try? files.removeItem(at: folder) }
        for useFolders in [false, true] {
            let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library-\(useFolders)"))
            // A longer existing title still owns its standalone track even though
            // the selected shows both have the shorter prefix “01”.
            let special = folder.appendingPathComponent("01 - Special.mp4")
            try Data([10]).write(to: special)
            let imported = await library.importURLs([special])
            let existing = try XCTUnwrap(imported)
            let inbox = folder.appendingPathComponent("Inbox-\(useFolders)")
            try files.createDirectory(at: inbox, withIntermediateDirectories: true)
            let standalone = inbox.appendingPathComponent("01 - Special.ja.srt")
            try Self.subtitles.write(to: standalone, atomically: true, encoding: .utf8)
            var selection = [standalone]
            var expected = [String: String]()
            for series in ["Show A", "Show B"] {
                let directory = folder.appendingPathComponent("\(series)-\(useFolders)", isDirectory: true)
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
                let video = directory.appendingPathComponent("01.mp4")
                try Data(series.utf8).write(to: video)
                let movie = await library.importURLs([video])
                expected[try XCTUnwrap(movie?.id)] = series
                let sub = directory.appendingPathComponent("01.srt")
                let translation = directory.appendingPathComponent("01.translated.srt")
                let timestamp = "1\n00:00:00,200 --> 00:00:02,800\n"
                try (timestamp + (series == "Show A" ? "春\n" : "夏\n")).write(to: sub, atomically: true, encoding: .utf8)
                try (timestamp + series + "\n").write(to: translation, atomically: true, encoding: .utf8)
                selection += [useFolders ? directory : video, sub, translation]
            }
            await library.importURLs(selection.reversed())
            XCTAssertNil(library.error)
            XCTAssertEqual(library.movies.count, 3)
            XCTAssertEqual(try library.track(for: existing)?.cues.count, 2)
            for movie in library.movies where movie.id != existing.id {
                let track = try XCTUnwrap(library.track(for: movie))
                let cue = try XCTUnwrap(track.cues.first)
                XCTAssertEqual(cue.text, expected[movie.id] == "Show A" ? "春" : "夏")
                let notes = try await library.translatedLines(for: movie, track: track)
                XCTAssertEqual(notes[cue.id], expected[movie.id])
            }
        }
    }

    @MainActor func testStandaloneSubtitlesCannotChangeDifferentMoviesWithSameName() async throws {
        let files = FileManager.default, folder = try Self.folder()
        defer { try? files.removeItem(at: folder) }
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        var sources = [URL](), movies = [LocalMovie]()
        for series in ["A", "B"] {
            let directory = folder.appendingPathComponent(series)
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("01.mp4")
            try Data(series.utf8).write(to: url)
            let imported = await library.importURLs([url])
            movies.append(try XCTUnwrap(imported))
            sources.append(url)
        }
        XCTAssertNotEqual(movies[0].id, movies[1].id)
        let inbox = folder.appendingPathComponent("Inbox")
        try files.createDirectory(at: inbox, withIntermediateDirectories: true)
        let subtitles = inbox.appendingPathComponent("01.srt")
        try Self.subtitles.write(to: subtitles, atomically: true, encoding: .utf8)
        await library.importURLs(sources + [subtitles])
        XCTAssertTrue(library.movies.allSatisfy { $0.subtitleFile == nil })
        XCTAssertNotNil(library.error)
        library.error = nil
        await library.openReceivedFile(subtitles, documentsDirectory: folder)
        XCTAssertTrue(library.movies.allSatisfy { $0.subtitleFile == nil })
        XCTAssertNotNil(library.error)
        XCTAssertNil(library.requestedPlayback)
        XCTAssertTrue(files.fileExists(atPath: subtitles.path))
        library.error = nil
        let selected = await library.importURLs([sources[0], subtitles])
        XCTAssertEqual(selected?.id, movies[0].id)
        XCTAssertNotNil(try library.track(for: movies[0]))
        XCTAssertNil(try library.track(for: movies[1]))
        XCTAssertNil(library.error)

        try await library.attachSubtitle(subtitles, to: movies[1].id)
        let translation = inbox.appendingPathComponent("01.translated.srt")
        try "1\n00:00:00,200 --> 00:00:02,800\nCats\n".write(to: translation, atomically: true, encoding: .utf8)
        await library.openReceivedFile(translation, documentsDirectory: folder)
        XCTAssertNotNil(library.error)
        XCTAssertNil(library.requestedPlayback)
        XCTAssertTrue(files.fileExists(atPath: translation.path))
        for movie in movies {
            let lines = try await library.translatedLines(for: movie, track: XCTUnwrap(library.track(for: movie)))
            XCTAssertTrue(lines.isEmpty)
        }
        library.error = nil
        let translated = await library.importURLs([sources[1], translation])
        XCTAssertEqual(translated?.id, movies[1].id)
        XCTAssertNil(library.error)
        let track = try XCTUnwrap(library.track(for: movies[1]))
        let lines = try await library.translatedLines(for: movies[1], track: track)
        XCTAssertEqual(lines[track.cues[0].id], "Cats")
    }

    private static func blockVideoIndex(_ index: URL) throws {
        // The provider copy succeeds, but the index write cannot replace a nonempty directory.
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: true)
        try Data([0]).write(to: index.appendingPathComponent("keep"))
    }

    @MainActor func testReceivedVideoSurvivesFailedIndexWrite() async throws {
        let fm = FileManager.default
        let folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let documents = folder.appendingPathComponent("Documents"), inbox = documents.appendingPathComponent("Inbox")
        let root = folder.appendingPathComponent("Library"), index = root.appendingPathComponent("library.json")
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let video = inbox.appendingPathComponent("Episode.mp4")
        let movieData = Data([1, 2, 3])
        try movieData.write(to: video)
        let library = VideoLibraryStore(directory: root)
        try Self.blockVideoIndex(index)
        await library.openReceivedFile(video, documentsDirectory: documents)
        XCTAssertNotNil(library.error)
        XCTAssertTrue(library.movies.isEmpty)
        XCTAssertTrue(library.states.isEmpty)
        XCTAssertTrue(library.dirtyStates.isEmpty)
        XCTAssertNil(library.requestedPlayback)
        XCTAssertEqual(try Data(contentsOf: video), movieData)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("Media").path).isEmpty)

        try fm.removeItem(at: index)
        library.error = nil
        await library.openReceivedFile(video, documentsDirectory: documents)
        let movie = try XCTUnwrap(library.movies.first)
        XCTAssertEqual(library.requestedPlayback?.movie.id, movie.id)
        XCTAssertFalse(fm.fileExists(atPath: video.path))
        let reopened = VideoLibraryStore(directory: root)
        XCTAssertEqual(reopened.movies.first?.id, movie.id)
        XCTAssertEqual(try Data(contentsOf: reopened.resolve(movie)), movieData)
    }

    @MainActor func testReceivedSubtitlesSurviveFailedIndexWrite() async throws {
        let fm = FileManager.default
        let folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let documents = folder.appendingPathComponent("Documents"), inbox = documents.appendingPathComponent("Inbox")
        let root = folder.appendingPathComponent("Library"), index = root.appendingPathComponent("library.json")
        let savedIndex = root.appendingPathComponent("previous.json")
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("Episode.mp4"), subtitle = inbox.appendingPathComponent("Episode.srt")
        let movieData = Data([1, 2, 3])
        try movieData.write(to: video)
        let library = VideoLibraryStore(directory: root)
        let imported = await library.importURLs([video])
        let movie = try XCTUnwrap(imported)
        try Self.subtitles.write(to: subtitle, atomically: true, encoding: .utf8)
        try fm.moveItem(at: index, to: savedIndex)
        try Self.blockVideoIndex(index)
        await library.openReceivedFile(subtitle, documentsDirectory: documents)
        XCTAssertNotNil(library.error)
        XCTAssertTrue(fm.fileExists(atPath: subtitle.path))
        XCTAssertNil(library.requestedPlayback)
        XCTAssertNil(library.movies.first?.subtitleFile)
        XCTAssertEqual(library.state(for: movie).subtitleHash.value, "")
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("Subtitles").path).isEmpty)

        try fm.removeItem(at: index)
        try fm.moveItem(at: savedIndex, to: index)
        library.error = nil
        await library.openReceivedFile(subtitle, documentsDirectory: documents)
        XCTAssertNil(library.error)
        XCTAssertFalse(fm.fileExists(atPath: subtitle.path))
        let reopened = VideoLibraryStore(directory: root)
        XCTAssertEqual(try reopened.track(for: movie)?.cues.count, 2)
        XCTAssertEqual(try Data(contentsOf: reopened.resolve(movie)), movieData)
    }

    @MainActor func testRemovalPreservesVideoAndSubtitlesWhenTheIndexCannotCommit() async throws {
        let fm = FileManager.default
        let folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Library")
        let source = folder.appendingPathComponent("Clip.mp4")
        let subtitle = folder.appendingPathComponent("Clip.ja.srt")
        let bytes = Data([1, 2, 3, 4])
        try bytes.write(to: source)
        try Self.subtitles.write(to: subtitle, atomically: true, encoding: .utf8)
        var cancelled = [String]()
        let library = VideoLibraryStore(directory: root, cancelTranscription: { cancelled.append($0) })
        let imported = await library.importURLs([source, subtitle])
        let movie = try XCTUnwrap(imported)
        cancelled.removeAll() // Attaching the original subtitles also ends transcription.
        let copy = try library.resolve(movie)
        let index = root.appendingPathComponent("library.json")
        let backup = root.appendingPathComponent("index.backup")
        try fm.moveItem(at: index, to: backup)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)
        try Data([1]).write(to: index.appendingPathComponent("block"))
        library.remove(movie)
        XCTAssertNotNil(library.error)
        XCTAssertEqual(library.movies.map(\.id), [movie.id])
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertEqual(try library.track(for: movie)?.cues.count, 2)
        XCTAssertTrue(cancelled.isEmpty)

        try fm.removeItem(at: index)
        try fm.moveItem(at: backup, to: index)
        let translations = root.appendingPathComponent("Translations")
        if fm.fileExists(atPath: translations.path) { try fm.removeItem(at: translations) }
        try Data([1]).write(to: translations)
        let readOnly = VideoLibraryStore(directory: root)
        XCTAssertTrue(readOnly.writesBlocked)
        readOnly.error = nil // Dismiss the startup warning before trying Remove.
        readOnly.remove(movie)
        XCTAssertTrue(readOnly.error?.contains("read-only") == true)
        XCTAssertEqual(readOnly.movies.map(\.id), [movie.id])
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertEqual(try readOnly.track(for: movie)?.cues.count, 2)

        try fm.removeItem(at: translations)
        var stale = movie
        stale.addedAt = movie.addedAt.addingTimeInterval(-10)
        library.remove(stale)
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        library.remove(movie)
        XCTAssertEqual(cancelled, [movie.id])
        XCTAssertTrue(VideoLibraryStore(directory: root).movies.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: copy.path))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    @MainActor func testStaleLinkRemovalCannotDeleteAReimportedCopy() async throws {
        let fm = FileManager.default, folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Library"), source = folder.appendingPathComponent("Clip.mp4")
        let bytes = Data([1, 2, 3, 4])
        try bytes.write(to: source)
        var cancelled = [String]()
        let library = VideoLibraryStore(directory: root, cancelTranscription: { cancelled.append($0) })
        let linked = await library.importURLs([source], storage: .external)
        let requested = try XCTUnwrap(linked)
        XCTAssertTrue(requested.isExternal)

        // A file open completes while “Remove from the list” is awaiting confirmation.
        let imported = await library.importURLs([source], openForPlayback: true)
        let copy = try XCTUnwrap(imported)
        XCTAssertEqual(copy.id, requested.id)
        XCTAssertEqual(copy.addedAt, requested.addedAt)
        XCTAssertNotNil(copy.localVideoFile)
        let path = try library.resolve(copy)
        library.remove(requested)
        XCTAssertNotNil(library.error)
        XCTAssertTrue(cancelled.isEmpty)
        XCTAssertEqual(library.movies.first?.localVideoFile, copy.localVideoFile)
        XCTAssertEqual(library.requestedPlayback?.movie.localVideoFile, copy.localVideoFile)
        XCTAssertEqual(VideoLibraryStore(directory: root).movies.first?.localVideoFile, copy.localVideoFile)
        XCTAssertEqual(try Data(contentsOf: path), bytes)

        // An attachment alone still allows removal, including the current subtitle.
        library.error = nil
        library.requestedPlayback = nil
        let subtitle = folder.appendingPathComponent("Clip.srt")
        try Self.subtitles.write(to: subtitle, atomically: true, encoding: .utf8)
        try await library.attachSubtitle(subtitle, to: copy.id)
        let track = try XCTUnwrap(library.movies.first?.subtitleFile)
        cancelled.removeAll()
        library.remove(copy)
        XCTAssertNil(library.error)
        XCTAssertEqual(cancelled, [copy.id])
        XCTAssertTrue(VideoLibraryStore(directory: root).movies.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: path.path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("Subtitles").appendingPathComponent(track).path))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    @MainActor func testStaleLinkRemovalCannotRemoveAReplacementBookmark() async throws {
        let fm = FileManager.default, folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        let first = folder.appendingPathComponent("First.mp4"), second = folder.appendingPathComponent("Second.mp4")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: first)
        try bytes.write(to: second)
        let linked = await library.importURLs([first], storage: .external)
        let requested = try XCTUnwrap(linked)
        let relinked = await library.importURLs([second], storage: .external)
        let current = try XCTUnwrap(relinked)
        XCTAssertEqual(current.id, requested.id)
        XCTAssertEqual(current.addedAt, requested.addedAt)
        XCTAssertNotEqual(current.bookmark, requested.bookmark)
        library.remove(requested)
        XCTAssertNotNil(library.error)
        XCTAssertEqual(library.movies.first?.bookmark, current.bookmark)
        library.error = nil
        library.remove(current)
        XCTAssertNil(library.error)
        XCTAssertTrue(VideoLibraryStore(directory: library.root).movies.isEmpty)
        XCTAssertEqual(try Data(contentsOf: first), bytes)
        XCTAssertEqual(try Data(contentsOf: second), bytes)
    }

    /// Simulate a quit immediately after the row and cleanup intent reached disk.
    private func writeRemovalSnapshot(_ root: URL, movies: [LocalMovie] = [], video: [String],
                                      subtitles: [String] = [], damaged: Bool = false) throws {
        var snapshot: [String: Any] = [
            "version": 1, "states": [:] as [String: Any], "dirtyStates": [], "dirtyTranslations": [],
            "movies": try JSONSerialization.jsonObject(with: JSONEncoder().encode(movies)),
            "pendingRemovals": video.map { ["folder": "Media", "name": $0] }
                + subtitles.map { ["folder": "Subtitles", "name": $0] }
        ]
        if damaged { snapshot["states"] = "broken" }
        try JSONSerialization.data(withJSONObject: snapshot).write(to: root.appendingPathComponent("library.json"))
    }

    @MainActor func testRemovalJournalReplaysOnlyUnreferencedOwnedFiles() throws {
        let fm = FileManager.default, root = try Self.folder()
        defer { try? fm.removeItem(at: root) }
        let media = root.appendingPathComponent("Media"), subs = root.appendingPathComponent("Subtitles")
        for folder in [media, subs] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let removed = ContentHash.text("remove") + ".mp4", detached = ContentHash.text("remove") + ".srt"
        let retained = ContentHash.text("keep"), linked = ContentHash.text("linked")
        let shared = ContentHash.text("shared") + ".srt", orphan = ContentHash.text("recover") + ".mov"
        for file in [removed, retained + ".mp4", linked + ".mp4", orphan] {
            try Data([1]).write(to: media.appendingPathComponent(file))
        }
        for file in [detached, shared] { try Data([1]).write(to: subs.appendingPathComponent(file)) }
        let rows = [
            LocalMovie(id: retained, title: "Reimport", bookmark: Data(), localVideoFile: retained + ".mp4",
                       subtitleFile: shared, addedAt: Date()),
            LocalMovie(id: linked, title: "External", bookmark: Data([1]), addedAt: Date())
        ]
        try writeRemovalSnapshot(root, movies: rows,
            video: [removed, retained + ".mp4", linked + ".mp4", ContentHash.text("already-gone") + ".mp4"],
            subtitles: [detached, shared])
        let store = VideoLibraryStore(directory: root)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.movies.map(\.id), [retained, linked])
        XCTAssertFalse(fm.fileExists(atPath: media.appendingPathComponent(removed).path))
        XCTAssertFalse(fm.fileExists(atPath: subs.appendingPathComponent(detached).path))
        for file in [retained + ".mp4", linked + ".mp4", orphan] {
            XCTAssertTrue(fm.fileExists(atPath: media.appendingPathComponent(file).path))
        }
        XCTAssertTrue(fm.fileExists(atPath: subs.appendingPathComponent(shared).path))
        let saved = try Data(contentsOf: root.appendingPathComponent("library.json"))
        XCTAssertNil((try JSONSerialization.jsonObject(with: saved) as? [String: Any])?["pendingRemovals"])
        // A later file of the same name must never be removed by stale intent.
        try Data([2]).write(to: media.appendingPathComponent(removed))
        _ = VideoLibraryStore(directory: root)
        XCTAssertEqual(try Data(contentsOf: media.appendingPathComponent(removed)), Data([2]))
    }

    @MainActor func testRemovalJournalSkipsReadOnlyAndDamagedSnapshots() throws {
        let fm = FileManager.default, root = try Self.folder()
        defer { try? fm.removeItem(at: root) }
        let media = root.appendingPathComponent("Media"), blocked = root.appendingPathComponent("Translations")
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        let name = ContentHash.text("rescue") + ".mp4", copy = media.appendingPathComponent(name)
        try Data([1]).write(to: copy)
        try writeRemovalSnapshot(root, video: [name])
        try Data([0]).write(to: blocked)
        XCTAssertTrue(VideoLibraryStore(directory: root).writesBlocked)
        XCTAssertTrue(fm.fileExists(atPath: copy.path))
        try fm.removeItem(at: blocked)
        try writeRemovalSnapshot(root, video: [name], damaged: true)
        let rescued = VideoLibraryStore(directory: root)
        XCTAssertEqual(rescued.movies.first?.localVideoFile, name)
        XCTAssertTrue(fm.fileExists(atPath: copy.path))
    }

    @MainActor func testVideoRecoveryAndSweepRespectFileOwnership() throws {
        let fm = FileManager.default, root = try Self.folder()
        defer { try? fm.removeItem(at: root) }
        let media = root.appendingPathComponent("Media")
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        let movie = media.appendingPathComponent(ContentHash.text("movie") + ".mp4")
        let staging = media.appendingPathComponent(UUID().uuidString + ".importing")
        let unrelated = media.appendingPathComponent("other.importing")
        let blocked = root.appendingPathComponent("Translations")
        for file in [movie, staging, unrelated, media.appendingPathComponent("legacy.mov"), blocked] {
            try Data([7]).write(to: file)
        }
        let folder = media.appendingPathComponent(UUID().uuidString + ".importing")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let sentinel = folder.appendingPathComponent("keep")
        try Data([8]).write(to: sentinel)
        try fm.createDirectory(at: media.appendingPathComponent(ContentHash.text("directory") + ".mov"),
                               withIntermediateDirectories: false)
        let link = media.appendingPathComponent(ContentHash.text("link") + ".mov")
        try fm.createSymbolicLink(at: link, withDestinationURL: movie)
        let library = VideoLibraryStore(directory: root)
        XCTAssertTrue(library.writesBlocked)
        XCTAssertEqual(library.movies.map(\.localVideoFile), [movie.lastPathComponent])
        XCTAssertTrue(fm.fileExists(atPath: staging.path))
        try fm.removeItem(at: blocked)
        _ = VideoLibraryStore(directory: root)
        XCTAssertFalse(fm.fileExists(atPath: staging.path))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data([8]))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([7]))
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: other.appendingPathComponent("Media"), withDestinationURL: media)
        try Data([9]).write(to: staging)
        XCTAssertTrue(VideoLibraryStore(directory: other).movies.isEmpty)
        XCTAssertEqual(try Data(contentsOf: staging), Data([9]))
    }

    @MainActor func testLegacyVideoRemovalProtectsUnknownFilesAndRecognizesExtensionlessImports() throws {
        let fm = FileManager.default, root = try Self.folder()
        defer { try? fm.removeItem(at: root) }
        let media = root.appendingPathComponent("Media")
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        let id = ContentHash.text("extensionless")
        let file = media.appendingPathComponent(id + ".")
        let foreign = media.appendingPathComponent("legacy.mov")
        try Data([4]).write(to: file)
        try Data([5]).write(to: foreign)
        let recovered = VideoLibraryStore(directory: root)
        XCTAssertEqual(recovered.movies.map(\.id), [id])
        let legacy = LocalMovie(id: "legacy", title: "Legacy", bookmark: Data(),
                                localVideoFile: foreign.lastPathComponent, addedAt: Date())
        let subs = root.appendingPathComponent("Subtitles")
        try fm.createDirectory(at: subs, withIntermediateDirectories: true)
        let track = subs.appendingPathComponent(ContentHash.text("subtitle") + ".")
        try Data([7]).write(to: track)
        var owned = try XCTUnwrap(recovered.movies.first)
        owned.subtitleFile = track.lastPathComponent
        try writeRemovalSnapshot(root, movies: [owned, legacy], video: [])
        let library = VideoLibraryStore(directory: root)
        for movie in library.movies { library.remove(movie) }
        XCTAssertNil(library.error)
        XCTAssertTrue(VideoLibraryStore(directory: root).movies.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertFalse(fm.fileExists(atPath: track.path))
        XCTAssertEqual(try Data(contentsOf: foreign), Data([5]))
    }

    @MainActor func testFailedVideoUnlinkRestoresRowAndClearsRemovalJournal() async throws {
        let fm = FileManager.default, folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Library"), source = folder.appendingPathComponent("Clip.mp4")
        try Data([1, 2, 3]).write(to: source)
        let library = VideoLibraryStore(directory: root)
        let imported = await library.importURLs([source])
        let movie = try XCTUnwrap(imported)
        let path = try library.resolve(movie)
        try fm.removeItem(at: path)
        // A directory is never an app-owned video, even with a matching filename.
        try fm.createDirectory(at: path, withIntermediateDirectories: false)
        let sentinel = path.appendingPathComponent("other")
        try Data([2]).write(to: sentinel)
        library.remove(movie)
        XCTAssertNotNil(library.error)
        XCTAssertEqual(library.movies.map(\.id), [movie.id])
        let saved = try Data(contentsOf: root.appendingPathComponent("library.json"))
        XCTAssertNil((try JSONSerialization.jsonObject(with: saved) as? [String: Any])?["pendingRemovals"])
        XCTAssertEqual(VideoLibraryStore(directory: root).movies.map(\.id), [movie.id])
        XCTAssertTrue(fm.fileExists(atPath: sentinel.path))
    }

    @MainActor func testReimportingSameMovieUnderDifferentExtensionKeepsOneOwnedCopy() async throws {
        let fm = FileManager.default
        let folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Library")
        let media = root.appendingPathComponent("Media")
        let original = folder.appendingPathComponent("Episode.mp4")
        let renamed = folder.appendingPathComponent("Episode.m4v")
        let bytes = Data([3, 2, 1])
        try bytes.write(to: original)
        try bytes.write(to: renamed)
        let library = VideoLibraryStore(directory: root)
        let first = await library.importURLs([original])
        let movie = try XCTUnwrap(first)
        library.savePosition(7, duration: 60, id: movie.id)
        let second = await library.importURLs([renamed])
        XCTAssertEqual(second?.id, movie.id)
        XCTAssertNil(library.error)
        let reopened = VideoLibraryStore(directory: root)
        XCTAssertEqual(reopened.movies.count, 1)
        let current = try XCTUnwrap(reopened.movies.first)
        XCTAssertEqual(try Data(contentsOf: reopened.resolve(current)), bytes)
        XCTAssertEqual(reopened.state(for: current).position.value, 7)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: media.path).count, 1)
        reopened.remove(current)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: media.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertEqual(try Data(contentsOf: renamed), bytes)
    }

    /// Files sent together arrive one by one. A subtitle that comes first finds no video, and its
    /// message is still shown while the video is imported.
    @MainActor func testReceivedVideoLeavesTheInboxWhileAnEarlierErrorIsShown() async throws {
        let fm = FileManager.default
        let folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let documents = folder.appendingPathComponent("Documents"), inbox = documents.appendingPathComponent("Inbox")
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let subtitle = inbox.appendingPathComponent("Episode.srt"), video = inbox.appendingPathComponent("Episode.mp4")
        try Self.subtitles.write(to: subtitle, atomically: true, encoding: .utf8)
        try Data([1, 2, 3]).write(to: video)
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))

        await library.openReceivedFile(subtitle, documentsDirectory: documents)
        XCTAssertNotNil(library.error)
        await library.openReceivedFile(video, documentsDirectory: documents)
        let movie = try XCTUnwrap(library.movies.first)
        XCTAssertEqual(try Data(contentsOf: library.resolve(movie)), Data([1, 2, 3]))
        XCTAssertFalse(fm.fileExists(atPath: video.path), "The library has its own copy; the one in the Inbox only takes room.")
    }

    /// Opening a standalone subtitle attaches and opens the matching video, or explains when none matches.
    @MainActor func testStandaloneSubtitleImportMatchesExistingVideoOrReportsMissingMatch() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let unmatched = source.appendingPathComponent("Unmatched.srt")
        try Self.subtitles.write(to: unmatched, atomically: true, encoding: .utf8)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "video-sub-tests-\(UUID().uuidString)"))
        let root = folder.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = VideoLibraryStore(directory: root, defaults: defaults)

        let missingResult = await library.importURLs([unmatched], openForPlayback: true)
        XCTAssertNil(missingResult)
        XCTAssertNotNil(library.error, "Opening an unmatched standalone subtitle explains that no video matched.")
        library.error = nil

        let video = source.appendingPathComponent("Matched.mp4")
        try await VideoTestClip.write(to: video, seconds: 2)
        let added = await library.importURLs([video])
        let movie = try XCTUnwrap(added)
        XCTAssertNil(movie.subtitleFile)

        let matchedSub = source.appendingPathComponent("Matched.ja.srt")
        try Self.subtitles.write(to: matchedSub, atomically: true, encoding: .utf8)
        let attached = await library.importURLs([matchedSub], openForPlayback: true)
        XCTAssertNil(library.error)
        XCTAssertEqual(attached?.id, movie.id)
        XCTAssertNotNil(attached?.subtitleFile)
        XCTAssertEqual(library.requestedPlayback?.movie.id, movie.id)

        // Even when the video was already open, translations must refresh it without replacing Japanese.
        let translatedSidecar = source.appendingPathComponent("Matched.translated.srt")
        let english = "1\n00:00:00,200 --> 00:00:02,800\nI like cats."
        try english.write(to: translatedSidecar, atomically: true, encoding: .utf8)
        library.requestedPlayback = nil
        let sidecarResult = await library.importURLs([translatedSidecar], openForPlayback: true)
        XCTAssertEqual(sidecarResult?.id, movie.id)
        XCTAssertEqual(library.requestedPlayback?.movie.subtitleFile, attached?.subtitleFile)
        XCTAssertNil(library.error)
        let track = try XCTUnwrap(library.track(for: movie))
        let first = try await library.translatedLines(for: movie, track: track)
        XCTAssertEqual(first, [track.cues[0].id: "I like cats."])
        let invalid = english.replacingOccurrences(of: "cats", with: "dogs") + "\n\n2\n00:00:03,400 --> 00:00:06,600\nWrong time"
        try invalid.write(to: translatedSidecar, atomically: true, encoding: .utf8)
        do {
            try await library.importTranslations(translatedSidecar, for: movie)
            XCTFail("Mismatched times must reject the entire translation")
        } catch is PretranslatedSRT.InvalidFile {}
        let reloaded = VideoLibraryStore(directory: root, defaults: defaults)
        let lines = try await reloaded.translatedLines(for: movie, track: track)
        XCTAssertEqual(lines, first)
        let replacement = try SubtitleTrack(data: Data(Self.subtitles.replacingOccurrences(of: "猫", with: "犬").utf8), filename: "alt.srt")
        let other = try await reloaded.translatedLines(for: movie, track: replacement)
        XCTAssertTrue(other.isEmpty, "Translations belong to the exact Japanese source")
    }

    @MainActor func testSubtitlesOpenedAloneNeverReplaceWhatAVideoShows() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        func srt(_ lines: String...) -> String {
            lines.enumerated().map { "\($0 + 1)\n00:00:0\($0 + 1),000 --> 00:00:0\($0 + 1),900\n\($1)\n" }.joined(separator: "\n")
        }
        func file(_ name: String, _ text: String) throws -> URL {
            let url = source.appendingPathComponent(name)
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        var movies: [LocalMovie] = []
        for (name, seconds) in [("Harbour 01", 2), ("Harbour 02", 3)] {
            let video = source.appendingPathComponent(name + ".mp4")
            try await VideoTestClip.write(to: video, seconds: seconds)
            let added = await library.importURLs([video])
            movies.append(try XCTUnwrap(added))
        }
        let japanese = srt("食べる", "飲む", "寝る")
        try await library.attachSubtitle(file("mine.srt", japanese), to: movies[0].id)
        try await library.importTranslations(file("notes.srt", srt("Eat\nMy note", "Drink")), for: movies[0])
        func shown() async throws -> [String?] {
            let track = try await library.loadTrack(for: movies[0])
            let cues = try XCTUnwrap(track)
            let lines = try await library.translatedLines(for: movies[0], track: cues)
            return cues.cues.flatMap { [$0.text, lines[$0.id]] }
        }
        let before = try await shown()
        XCTAssertEqual(before, ["食べる", "Eat\nMy note", "飲む", "Drink", "寝る", nil])

        for files in [["Harbour 01.ja.srt": srt("別の行")],
                      ["Harbour 01.ja.srt": srt("別の行"), "Harbour 01.translated.srt": srt("Another line")],
                      ["Harbour 01.translated.srt": srt("Eat", "Drink")],
                      ["Harbour 01.en.srt": srt("English")]] {
            library.error = nil
            let result = await library.importURLs(try files.map { try file($0.key, $0.value) }, openForPlayback: true)
            XCTAssertNil(result)
            XCTAssertNotNil(library.error, "\(files.keys)")
            XCTAssertNil(library.requestedPlayback)
            let after = try await shown()
            XCTAssertEqual(after, before, "\(files.keys)")
        }
        library.error = nil
        // The same content with other bytes is no replacement, and must not hide its translations.
        let same = await library.importURLs([try file("Harbour 01.ja.srt", japanese + "\n\n\n")])
        XCTAssertEqual(same?.id, movies[0].id)
        XCTAssertNil(library.error)
        let unchanged = try await shown()
        XCTAssertEqual(unchanged, before)
        // One video that keeps its subtitles does not stop the others.
        _ = await library.importURLs([try file("Harbour 01.ja.srt", srt("別の行")), try file("Harbour 02.ja.srt", srt("猫"))])
        XCTAssertTrue(library.error?.contains("Harbour 01") == true && library.error?.contains("Harbour 02") == false, library.error ?? "")
        XCTAssertNotNil(library.movies.first { $0.id == movies[1].id }?.subtitleFile)
        library.error = nil
        // Lines that have no translation yet can be added.
        _ = await library.importURLs([try file("Harbour 01.translated.srt", "3\n00:00:03,000 --> 00:00:03,900\nSleep\n")])
        XCTAssertNil(library.error)
        let added = try await shown()
        XCTAssertEqual(added, ["食べる", "Eat\nMy note", "飲む", "Drink", "寝る", "Sleep"])
    }

    private func catalogueEntry(_ title: String, show: String? = nil, season: Int? = nil,
                                episode: Int? = nil, bytes: Int = 10) -> BookSyncVideo {
        let hash = ContentHash.text(title)
        return BookSyncVideo(id: hash, title: title, container: "mp4", bytes: bytes, digest: hash,
                             japanese: hash, translated: hash, show: show, season: season, episode: episode)
    }

    func testBookSyncGroupsLegacyTitlesAndExplicitSeasonsWithoutChangingKeys() throws {
        let legacy = catalogueEntry("Frieren-e13")
        let data = try JSONEncoder().encode(legacy)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(original["show"])
        let old = try JSONDecoder().decode(BookSyncVideo.self, from: data)
        XCTAssertEqual(old.episodeInfo, VideoEpisode(show: "Frieren", episode: 13))
        let custom = catalogueEntry("Episode", show: "Frieren", season: 2, episode: 1)
        let standalone = catalogueEntry("Frieren-e12", show: "")
        let groups = VideoShowGroup.group([custom, standalone, old, catalogueEntry("FRIEREN S01E03"),
                                          catalogueEntry("Frieren - 002"), catalogueEntry("A Movie 2026")])
        XCTAssertEqual(groups.map(\.id), ["frieren", ""])
        XCTAssertEqual(groups[0].items.map(\.episodeInfo.episode), [2, 3, 13, 1])
        XCTAssertEqual(Set(groups[1].items.map(\.title)), ["A Movie 2026", "Frieren-e12"])
        let local = LocalMovie(id: custom.id, title: "Episode", bookmark: Data(), addedAt: Date(),
                               show: "Frieren", season: 2, episode: 1)
        XCTAssertEqual(VideoShowGroup.group([local]).first?.id, "frieren")
        XCTAssertEqual(local.episodeInfo, custom.episodeInfo)
        var moved = custom
        moved.show = "Other"
        XCTAssertEqual(custom.key, moved.key)
        XCTAssertEqual(custom.partKey(0), moved.partKey(0))
        XCTAssertEqual(custom.sourceKey, moved.sourceKey)
        XCTAssertEqual(custom.translationKey, moved.translationKey)
        XCTAssertTrue(standalone.isValid)
        for invalid in ["\n", "Leading ", "Trailing\u{7F}mark", String(repeating: "空", count: 86)] {
            XCTAssertFalse(catalogueEntry("Any", show: invalid).isValid)
        }
        XCTAssertFalse(catalogueEntry("Any", show: "", episode: 1).isValid)
        XCTAssertFalse(catalogueEntry("Any", show: "Name", season: -1).isValid)
        XCTAssertFalse(catalogueEntry("Any", show: "Name", episode: 10_000).isValid)
    }

    func testBookSyncEpisodeMarkerTakesPrecedenceOverNumbersInShowName() {
        XCTAssertEqual(VideoEpisode.inferred("Mob Psycho 100 - S01E06"),
                       VideoEpisode(show: "Mob Psycho 100", season: 1, episode: 6))
        XCTAssertEqual(VideoEpisode.inferred("Mob Psycho 100 - Episode 02"), VideoEpisode(show: "Mob Psycho 100", episode: 2))
        XCTAssertEqual(VideoEpisode.inferred("Mob Psycho 100 - S01E12 - Finale 2"),
                       VideoEpisode(show: "Mob Psycho 100", season: 1, episode: 12))
        XCTAssertEqual(VideoEpisode.inferred("Kaiju No. 8 - S01E02"), VideoEpisode(show: "Kaiju No. 8", season: 1, episode: 2))
        XCTAssertEqual(VideoEpisode.inferred("Steins;Gate 0 - S01E01"), VideoEpisode(show: "Steins;Gate 0", season: 1, episode: 1))
        XCTAssertEqual(VideoEpisode.inferred("Zom 100 - Bucket List of the Dead - S01E03"),
                       VideoEpisode(show: "Zom 100 - Bucket List of the Dead", season: 1, episode: 3))
        XCTAssertEqual(VideoEpisode.inferred("Show - 07 - S02E03"), VideoEpisode(show: "Show - 07", season: 2, episode: 3))
    }

    /// The cases that the shared core and Android run too.
    private func sharedCases<Case: Decodable>(_ name: String) throws -> [Case] {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Reads its cases from the Mac's checkout, which a device cannot.")
        #else
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Dependencies/SuiStudyCore/fixtures/videos").standardizedFileURL
        return try JSONDecoder().decode([Case].self, from: Data(contentsOf: fixtures.appendingPathComponent(name)))
        #endif
    }

    private struct SharedEpisode: Decodable {
        let show: String?
        let season: Int?
        let episode: Int?
        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            show = try row.decodeIfPresent(String.self)
            season = try row.decodeIfPresent(Int.self)
            episode = try row.decodeIfPresent(Int.self)
        }
        var info: VideoEpisode { VideoEpisode(show: show, season: season, episode: episode) }
    }

    func testBookSyncSharedEpisodeNames() throws {
        struct Case: Decodable {
            let name: String
            let titles: [String]
            let shows: [String]?
            let doubtful: Bool?
            let episodes: [SharedEpisode?]
        }
        for item in try sharedCases("episodes.json") as [Case] {
            XCTAssertEqual(VideoNames.read(item.titles, shows: item.shows ?? [], doubtful: item.doubtful == true), item.episodes.map { $0?.info ?? VideoEpisode() }, item.name)
        }
    }

    /// Sorting names needs the device's own language rules, so each app sorts. The order is the same.
    func testBookSyncSharedEpisodeOrder() throws {
        struct Item: Decodable {
            let title: String
            let info: VideoEpisode
            init(from decoder: Decoder) throws {
                var row = try decoder.unkeyedContainer()
                title = try row.decode(String.self)
                info = VideoEpisode(show: try row.decodeIfPresent(String.self), season: try row.decodeIfPresent(Int.self),
                                    episode: try row.decodeIfPresent(Int.self))
            }
        }
        struct Folder: Decodable, Equatable {
            let name: String?
            let titles: [String]
        }
        struct Case: Decodable {
            let name: String
            let items: [Item]
            let folders: [Folder]
        }
        for item in try sharedCases("episode-order.json") as [Case] {
            let entries = item.items.map { catalogueEntry($0.title, show: $0.info.show ?? "", season: $0.info.season, episode: $0.info.episode) }
            for given in [entries, entries.reversed()] {
                let folders = VideoShowGroup.group(given).map { Folder(name: $0.name.flatMap { $0.isEmpty ? nil : $0 }, titles: $0.items.map(\.title)) }
                XCTAssertEqual(folders, item.folders, item.name)
            }
        }
    }

    @MainActor func testBookSyncNumberThatCanBelongToAFilmNeedsANeighbour() throws {
        let files = try Self.folder()
        defer { try? FileManager.default.removeItem(at: files); VideoNames.learn([BookSyncVideo](), from: .bookSync) }
        let film = catalogueEntry("Paper Moon 3"), ninth = catalogueEntry("Harbour 9"), tenth = catalogueEntry("Harbour 10")
        VideoNames.learn([film, ninth], from: .bookSync)
        XCTAssertNil(film.episodeInfo.showKey)
        XCTAssertNil(ninth.episodeInfo.showKey)
        VideoNames.learn([film, ninth, tenth], from: .bookSync)
        XCTAssertNil(film.episodeInfo.showKey)
        XCTAssertEqual([ninth, tenth].map(\.episodeInfo), [9, 10].map { VideoEpisode(show: "Harbour", episode: $0) })
        XCTAssertEqual(VideoShowGroup.group([film, tenth, ninth]).map(\.id), ["harbour", ""])
    }

    @MainActor func testBookSyncExplainsPartialUploadsOnlyOnStorageFailure() throws {
        let problem = try XCTUnwrap(VideoTransfers.uploadStorageIssue(HttpSyncError("full", statusCode: 507)))
        XCTAssertTrue(problem.contains("resume"))
        XCTAssertTrue(problem.contains("KV store"))
        XCTAssertNil(VideoTransfers.uploadStorageIssue(HttpSyncError("revoked", statusCode: 401)))
        XCTAssertNil(VideoTransfers.uploadStorageIssue(URLError(.timedOut)))
    }

    @MainActor func testBookSyncUploadOfASingleEpisodeSuggestsTheKnownShowAndNeverGuessesStandalone() throws {
        defer { VideoNames.learn([BookSyncVideo](), from: .bookSync); VideoNames.learn([LocalMovie](), from: .device) }
        let movie = LocalMovie(id: ContentHash.text("copy"), title: "Harbour 12", bookmark: Data(), addedAt: Date())
        func suggest(_ movie: LocalMovie, _ remote: [BookSyncVideo]) -> (info: VideoEpisode, decided: Bool) {
            VideoNames.learn([movie], from: .device) // As the library does with its videos.
            VideoNames.learn(remote, from: .bookSync)
            return VideoUploadForm.suggestion(for: movie, remote: remote)
        }
        let eleventh = catalogueEntry("Harbour 11", show: "Harbour", episode: 11)
        let known = suggest(movie, [eleventh])
        XCTAssertEqual(known.info, VideoEpisode(show: "Harbour", episode: 12))
        XCTAssertTrue(known.decided)
        let unknown = suggest(movie, [])
        XCTAssertNil(unknown.info.showKey)
        XCTAssertFalse(unknown.decided)
        XCTAssertNil(VideoUploadForm.standalone(decided: unknown.decided).show, "Nothing known is no decision")
        var alone = movie
        alone.show = ""
        XCTAssertTrue(suggest(alone, [eleventh]).decided)
        XCTAssertEqual(VideoUploadForm.standalone(decided: true).show, "")
    }

    @MainActor func testBookSyncOldEntryKeepsTheShowItsNeighboursGiveIt() throws {
        let files = try Self.folder()
        defer { try? FileManager.default.removeItem(at: files); VideoNames.learn([BookSyncVideo](), from: .bookSync) }
        let twelfth = catalogueEntry("Harbour 12"), film = catalogueEntry("Paper Moon 3")
        let media = files.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        for item in [twelfth, film] { try Data([1]).write(to: media.appendingPathComponent(item.id + ".mp4")) }
        let library = VideoLibraryStore(directory: files)
        VideoNames.learn([twelfth, film, catalogueEntry("Harbour 11")], from: .bookSync)
        try library.applyEpisodes([twelfth, film])
        func shows(_ library: VideoLibraryStore) -> [String: String?] {
            Dictionary(uniqueKeysWithValues: library.movies.map { ($0.id, $0.show) })
        }
        XCTAssertEqual(shows(library), [twelfth.id: "Harbour", film.id: nil])
        // The neighbours may never be on this device, so the show is saved with the video.
        VideoNames.learn([BookSyncVideo](), from: .bookSync)
        let reopened = VideoLibraryStore(directory: files)
        XCTAssertEqual(shows(reopened), [twelfth.id: "Harbour", film.id: nil])
        XCTAssertEqual(reopened.movies.first { $0.id == twelfth.id }?.episode, 12)
    }

    func testBookSyncDashedEpisodeTakesPrecedenceOverBareNumbersInShowName() {
        XCTAssertEqual(VideoEpisode.inferred("Mob Psycho 100 - 05 [1080p]"), VideoEpisode(show: "Mob Psycho 100", episode: 5))
        XCTAssertEqual(VideoEpisode.inferred("モブサイコ100 – 05 [1080p]"), VideoEpisode(show: "モブサイコ100", episode: 5))
        XCTAssertEqual(VideoEpisode.inferred("怪獣 8 号 — 003"), VideoEpisode(show: "怪獣 8 号", episode: 3))
        XCTAssertEqual(VideoEpisode.inferred("Show 07"), VideoEpisode(show: "Show", episode: 7))
        XCTAssertEqual(VideoEpisode.inferred("Show_07_1080p"), VideoEpisode(show: "Show", episode: 7))
        XCTAssertEqual(VideoEpisode.inferred("Show - 012"), VideoEpisode(show: "Show", episode: 12))
    }

    func testBookSyncAudioPrefersJapaneseOnlyWithoutAnExplicitChoice() {
        let languages: [String?] = ["eng", nil, "jpn"]
        XCTAssertEqual(VideoAudioChoice.mediaOption(saved: ""), ":audio-language=ja,jpn,any")
        XCTAssertEqual(VideoAudioChoice.preferredIndex(saved: "", languages: languages), 2)
        XCTAssertEqual(VideoAudioChoice.preferredIndex(saved: "", languages: ["en", "JA-JP"]), 1)
        XCTAssertEqual(VideoAudioChoice.preferredIndex(saved: "", languages: ["ja", "en"]), 0)
        XCTAssertNil(VideoAudioChoice.preferredIndex(saved: "", languages: ["en", nil]))
        XCTAssertEqual(VideoAudioChoice.mediaOption(saved: "0"), ":audio-track=0")
        XCTAssertEqual(VideoAudioChoice.preferredIndex(saved: "0", languages: languages), 0)
        XCTAssertEqual(VideoAudioChoice.preferredIndex(saved: "1", languages: languages), 1)
        XCTAssertEqual(VideoAudioChoice.preferredIndex(saved: "7", languages: languages), 2)
    }

    @MainActor func testBookSyncPinnedCaptionFollowsCurrentRecommendation() throws {
        let pinned = catalogueEntry("Show S01E25")
        let next = catalogueEntry("Show S02E01")
        let label = try XCTUnwrap(pinned.episodeInfo.label)
        XCTAssertEqual(VideoBookSyncView.showCaption(pinned, installed: false, suggestion: pinned), "Up next · \(label)")
        XCTAssertEqual(VideoBookSyncView.showCaption(pinned, installed: false, suggestion: nil), label)
        XCTAssertEqual(VideoBookSyncView.showCaption(pinned, installed: false, suggestion: next), label)
        XCTAssertEqual(VideoBookSyncView.showCaption(pinned, installed: true, suggestion: next), "On device · \(label)")
    }

    @MainActor func testBookSyncSkipsUnnumberedExtrasAcrossSeasons() throws {
        let files = try Self.folder()
        defer { try? FileManager.default.removeItem(at: files) }
        let library = VideoLibraryStore(directory: files)
        let finale = catalogueEntry("Show S01E25")
        let credits = catalogueEntry("Creditless opening", show: "Show", season: 1)
        let premiere = catalogueEntry("New season", show: "Show", season: 2, episode: 1)
        let bonus = catalogueEntry("A short clip", show: "Show")
        let group = try XCTUnwrap(VideoShowGroup.group([credits, premiere, bonus, finale]).first)
        XCTAssertEqual(group.items.map(\.id), [finale.id, premiere.id, bonus.id, credits.id])

        let partial = VideoProgress(positionMs: 40_000, durationMs: 100_000, updatedAtMs: 2)
        let complete = VideoProgress(positionMs: 100_000, durationMs: 100_000, updatedAtMs: 1)
        func next(_ history: [String: VideoProgress], installed: Set<String> = []) -> String? {
            library.suggestedEpisode(in: group.items, installed: installed, watched: history)?.id
        }
        XCTAssertEqual(next([credits.id: partial]), finale.id)
        XCTAssertEqual(next([bonus.id: complete]), finale.id)
        XCTAssertEqual(next([finale.id: complete]), premiere.id)
        XCTAssertEqual(next([finale.id: complete, credits.id: partial]), premiere.id)
        XCTAssertEqual(next([credits.id: partial], installed: [finale.id]), premiere.id)
        XCTAssertNil(next([premiere.id: complete, bonus.id: partial]))
        XCTAssertNil(next([:], installed: [finale.id, premiere.id]))
    }

    /// The list shows specials (season 0) above the first season, but nobody starts a show with them.
    @MainActor func testBookSyncSuggestsSpecialsAfterTheSeasons() throws {
        let files = try Self.folder()
        defer { try? FileManager.default.removeItem(at: files) }
        let library = VideoLibraryStore(directory: files)
        let special = catalogueEntry("Show S00E01"), extra = catalogueEntry("Show S00E02")
        let first = catalogueEntry("Show S01E01"), second = catalogueEntry("Show S01E02")
        let items = try XCTUnwrap(VideoShowGroup.group([second, extra, first, special]).first).items
        XCTAssertEqual(items.map(\.id), [special.id, extra.id, first.id, second.id])
        let partial = VideoProgress(positionMs: 40_000, durationMs: 100_000, updatedAtMs: 2)
        let complete = VideoProgress(positionMs: 100_000, durationMs: 100_000, updatedAtMs: 1)
        func next(_ history: [String: VideoProgress], installed: Set<String> = [], failed: Set<String> = []) -> String? {
            library.suggestedEpisode(in: items, installed: installed, watched: history, failed: failed)?.id
        }
        XCTAssertEqual(next([:]), first.id)
        XCTAssertEqual(next([special.id: complete]), first.id, "a special says nothing about the seasons")
        XCTAssertEqual(next([special.id: partial]), special.id, "one that was begun is finished first")
        XCTAssertEqual(next([first.id: complete, special.id: partial]), second.id)
        XCTAssertEqual(next([first.id: complete, second.id: complete]), special.id)
        XCTAssertEqual(next([second.id: complete, special.id: complete]), extra.id)
        XCTAssertEqual(next([:], installed: [first.id, second.id]), special.id)
        XCTAssertNil(next([second.id: complete, extra.id: complete]))
        XCTAssertNil(next([:], failed: [extra.id]), "part of the history is unknown")
        XCTAssertEqual(library.suggestedEpisode(in: [special, extra], installed: [], watched: [:])?.id, special.id)
    }

    @MainActor func testBookSyncPreservesRecommendationsForUnnumberedFolders() throws {
        let files = try Self.folder()
        defer { try? FileManager.default.removeItem(at: files) }
        let library = VideoLibraryStore(directory: files)
        let first = catalogueEntry("First clip", show: "Shorts")
        let second = catalogueEntry("Second clip", show: "Shorts")
        let clips = VideoShowGroup.group([second, first]).flatMap(\.items)
        XCTAssertEqual(library.suggestedEpisode(in: clips, installed: [], watched: [:])?.id, first.id)
        let done = VideoProgress(positionMs: 90_000, durationMs: 90_000, updatedAtMs: 1)
        XCTAssertEqual(library.suggestedEpisode(in: clips, installed: [], watched: [first.id: done])?.id, second.id)
        XCTAssertNil(library.suggestedEpisode(in: clips, installed: [second.id], watched: [first.id: done]))
    }


    @MainActor func testBookSyncNextEpisodeUsesUninstalledHistoryAndRespectsLaterRewinds() async throws {
        let files = try Self.folder()
        defer { try? FileManager.default.removeItem(at: files) }
        let library = VideoLibraryStore(directory: files)
        let episodes = (12...16).map { catalogueEntry("Frieren-e\($0)") }
        let id = episodes[1].id
        let kv = MemoryVideoKV(), store = BookSyncVideoStore(transport: kv)
        let key = VideoProgress.prefix + id + "/"
        func seed(_ writer: String, time: Int64, at: Int64) async throws {
            let value = VideoProgress(positionMs: time, durationMs: 1_470_000, updatedAtMs: at)
            _ = try await kv.put(key: key + String(repeating: writer, count: 32) + ".json",
                                 contentType: "application/json", body: JSONEncoder().encode(value))
        }
        try await seed("a", time: 1_470_000, at: 1)
        try await seed("b", time: 783_599, at: 2)
        try await seed("c", time: 1_480_000, at: 3)
        let watched = try await store.watched(episodes).points
        XCTAssertEqual(watched[id]?.positionMs, 783_599)
        XCTAssertNil(library.states[id])
        XCTAssertEqual(library.suggestedEpisode(in: episodes, installed: [], watched: watched)?.id, id)
        XCTAssertEqual(library.suggestedEpisode(in: episodes, installed: [id, episodes[4].id], watched: watched)?.episodeInfo.episode, 14)
        XCTAssertEqual(library.suggestedEpisode(in: episodes, installed: [id], watched: [:])?.episodeInfo.episode, 12)
        try await seed("a", time: 1_450_000, at: 4)
        let finished = try await store.watched(episodes).points
        XCTAssertEqual(library.suggestedEpisode(in: episodes, installed: [], watched: finished)?.episodeInfo.episode, 14)
        XCTAssertNil(library.suggestedEpisode(in: episodes, installed: Set(episodes.suffix(3).map(\.id)), watched: finished))
        XCTAssertNil(library.suggestedEpisode(in: [catalogueEntry("Film")], installed: [], watched: [:]))
    }

    func testBookSyncCatalogueRefreshReadsOnlyChangedMetadataAndRespectsAccounts() async throws {
        let cloud = MemoryVideoKV()
        let account = UUID().uuidString
        func add(_ entry: BookSyncVideo) async throws {
            _ = try await cloud.put(key: entry.key, contentType: "application/json", body: JSONEncoder().encode(entry))
        }
        for index in 1...250 { try await add(catalogueEntry("Series-e\(index)")) }
        let store = BookSyncVideoStore(transport: cloud, account: account)
        let result = try await store.list()
        XCTAssertEqual(result.count, 250)
        var reads = await cloud.readCount
        XCTAssertEqual(reads, 250)
        var item = result[0]
        item.show = "Reassigned"
        try await add(item)
        let fresh = try await BookSyncVideoStore(transport: cloud, account: account).list()
        XCTAssertEqual(fresh.first(where: { $0.id == item.id })?.show, "Reassigned")
        reads = await cloud.readCount
        XCTAssertEqual(reads, 251)
        let other = try await BookSyncVideoStore(transport: cloud).list()
        reads = await cloud.readCount
        XCTAssertEqual(reads, 501)
        XCTAssertEqual(other.count, 250)
        try await cloud.delete(key: item.key)
        let removed = try await store.list()
        XCTAssertFalse(removed.contains(where: { $0.id == item.id }))
    }

    func testBookSyncBulkCatalogueReads250EpisodesInOneGETAndCachesByAccount() async throws {
        let cloud = MemoryVideoKV(), account = UUID().uuidString
        let store = BookSyncVideoStore(transport: cloud, account: account)
        var rows = [String: String]()
        let entries = (1...250).map { (number: Int) in catalogueEntry("日本語 \"E\(number)\"", show: "日本語", season: 1, episode: number) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        for item in entries {
            let raw = try encoder.encode(item)
            _ = try await cloud.put(key: item.key, contentType: "application/json", body: raw)
            rows[item.id] = String(decoding: raw, as: UTF8.self)
        }
        _ = try await cloud.put(key: BookSyncVideo.catalogueKey, contentType: "application/json", body: encoder.encode(rows))
        let result = try await store.list()
        XCTAssertEqual(result, entries)
        let again = try await BookSyncVideoStore(transport: cloud, account: account).list()
        XCTAssertEqual(result, again)
        let reads = await cloud.readKeys
        XCTAssertEqual(reads, [BookSyncVideo.catalogueKey])
        _ = try await BookSyncVideoStore(transport: cloud).list()
        let afterSwitch = await cloud.readKeys
        XCTAssertEqual(afterSwitch, [BookSyncVideo.catalogueKey, BookSyncVideo.catalogueKey])
        let downloads = await cloud.downloadKeys
        XCTAssertTrue(downloads.isEmpty)
    }

    func testBookSyncBulkCatalogueOnlyUsesExactListedRowsAndValidMetadata() async throws {
        let cloud = MemoryVideoKV(), store = BookSyncVideoStore(transport: cloud)
        var rows = [String: String]()
        let items = (1...7).map { catalogueEntry("A-e\($0)", show: $0 == 6 ? "Invalid " : "Alpha", episode: $0) }
        for item in items {
            let raw = try JSONEncoder().encode(item)
            _ = try await cloud.put(key: item.key, contentType: "application/json", body: raw)
            rows[item.id] = String(decoding: raw, as: UTF8.self)
        }
        rows[items[1].id] = rows[items[1].id]?.replacingOccurrences(of: "Alpha", with: "Gamma") // same byte count
        rows[items[2].id] = nil
        await cloud.listSize(111, for: items[3].key)
        await cloud.listETag("other", for: items[4].key)
        try await cloud.delete(key: items[6].key)
        _ = try await cloud.put(key: BookSyncVideo.catalogueKey, contentType: "application/json", body: JSONEncoder().encode(rows))
        let result = try await store.list()
        XCTAssertEqual(result, Array(items.prefix(5)))
        let reads = await cloud.readKeys
        XCTAssertEqual(reads.first, BookSyncVideo.catalogueKey)
        XCTAssertEqual(Set(reads.dropFirst()), Set(items[1...4].map(\.key)))
    }

    func testBookSyncBrokenMissingOrOversizedCatalogueCannotHideVideos() async throws {
        let item = catalogueEntry("A-e1")
        for (index, payload) in [Data("{".utf8), Data("{}".utf8), Data(repeating: 0, count: BookSyncVideo.catalogueLimit + 1)].enumerated() {
            let cloud = MemoryVideoKV(), store = BookSyncVideoStore(transport: cloud)
            _ = try await cloud.put(key: item.key, contentType: "application/json", body: JSONEncoder().encode(item))
            _ = try await cloud.put(key: BookSyncVideo.catalogueKey, contentType: "application/json", body: payload)
            if index == 1 { await cloud.failRead(BookSyncVideo.catalogueKey) }
            let result = try await store.list()
            XCTAssertEqual(result, [item])
            let reads = await cloud.readKeys
            XCTAssertEqual(reads, index == 2 ? [item.key] : [BookSyncVideo.catalogueKey, item.key])
        }
    }

    func testBookSyncPartialHistorySurvivesOneBadGETButOutageIsReported() async throws {
        let kv = MemoryVideoKV(), store = BookSyncVideoStore(transport: kv)
        let episodes = [catalogueEntry("Show-e1"), catalogueEntry("Show-e2")]
        let history = VideoProgress(positionMs: 5000, durationMs: 6000, updatedAtMs: 1000)
        let keys = episodes.map { VideoProgress.prefix + $0.id + "/" + String(repeating: "a", count: 32) + ".json" }
        for key in keys { _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(history)) }
        await kv.failRead(keys[0])
        let result = try await store.watched(episodes)
        XCTAssertEqual(result.points, [episodes[1].id: history])
        XCTAssertEqual(result.failed, [episodes[0].id])
        await kv.failRead(keys[1])
        do {
            _ = try await BookSyncVideoStore(transport: kv).watched(episodes)
            XCTFail("An outage must not make watched shows look new.")
        } catch let error as URLError { XCTAssertEqual(error.code, .badServerResponse) }
    }

    func testBookSyncProgressUsesActualPartBytesAndIgnoresUnrelatedTransfers() {
        let size = BookSyncVideo.partBytes
        let item = catalogueEntry("Video", bytes: size + size / 2)
        func sample(_ key: String, _ done: Int, _ upload: Bool = false) -> Double? {
            item.downloadFraction(.init(key: key, uploading: upload, completed: Int64(done), total: -1))
        }
        XCTAssertEqual(sample(item.partKey(0), size / 2), 1.0 / 3)
        XCTAssertEqual(sample(item.partKey(0), size), 2.0 / 3)
        XCTAssertEqual(sample(item.partKey(1), size / 8), 0.75)
        XCTAssertEqual(sample(item.partKey(1), size), 1)
        XCTAssertNil(sample(item.partKey(2), size))
        XCTAssertNil(sample(item.sourceKey, size))
        XCTAssertNil(sample(item.partKey(0), size, true))
        XCTAssertNil(sample(catalogueEntry("Different").partKey(0), size))
    }


    func testBookSyncVideoQuotaCountsAllPartsAndPeakBeforePublishingASmallerEntry() throws {
        let mb = 1024 * 1024
        let item = BookSyncVideo(id: ContentHash.text("episode"), title: "Episode", container: "mp4",
                                 bytes: 600 * mb, digest: ContentHash.text("movie"),
                                 japanese: ContentHash.text("ja"), translated: ContentHash.text("en"))
        var assets = [String: HttpSyncKvKeyMeta]()
        func check(_ storage: HttpSyncKvList.Storage) throws {
            try item.checkStorage(storage, assets: assets, sourceBytes: 100, translationBytes: 150, entryBytes: 500)
        }
        XCTAssertThrowsError(try check(.init(usedBytes: 0, limitBytes: 500 * mb, usedFiles: 0, limitFiles: 100, entryBytes: nil)))
        for index in 0..<15 {
            let key = item.partKey(index)
            assets[key] = .init(key: key, lastModified: "", size: BookSyncVideo.partBytes)
        }
        // A previous 1,000-byte entry is replaced only after both subtitles have landed.
        let used = 480 * mb + 1_000
        let peak = item.bytes + 1_250
        XCTAssertThrowsError(try check(.init(usedBytes: used, limitBytes: peak - 1, usedFiles: 16, limitFiles: 22, entryBytes: 1_000)))
        XCTAssertNoThrow(try check(.init(usedBytes: used, limitBytes: peak, usedFiles: 16, limitFiles: 22, entryBytes: 1_000)))
        assets[item.partKey(0)]?.size = -1
        XCTAssertThrowsError(try check(.init(usedBytes: used, limitBytes: peak, usedFiles: 16, limitFiles: 22, entryBytes: 1_000)))
    }

    @MainActor func testBookSyncVideoQuotaChecksBeforeWritingAndCreditsOnlyExistingFiles() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Episode.mp4"), subtitle = folder.appendingPathComponent("Episode.ja.srt")
        try Data(repeating: 4, count: 600 * 1024).write(to: video)
        try Self.subtitles.write(to: subtitle, atomically: true, encoding: .utf8)
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        let added = await library.importURLs([video, subtitle])
        // Import returns the initial movie, before the selected subtitle was attached.
        let movie = try XCTUnwrap(library.movies.first { $0.id == added?.id })
        XCTAssertNotNil(movie.subtitleFile)
        let track = try XCTUnwrap(library.track(for: movie))
        func source(_ line: String) -> VideoTransferSource {
            VideoTransferSource(movie: movie, root: library.root, track: track, lines: [track.cues[0].id: line])
        }
        let files = source("I like cats.")
        // A legacy server without storage metadata accepts the same files.
        let legacy = MemoryVideoKV()
        let entry = try await BookSyncVideoStore(transport: legacy).upload(files) { _ in }
        let expected = await legacy.bodies
        XCTAssertEqual(expected.count, 4)
        let total = expected.values.reduce(0) { $0 + $1.count }

        let kv = MemoryVideoKV(), store = BookSyncVideoStore(transport: kv)
        func refused(_ input: VideoTransferSource) async throws {
            let writes = await kv.writeCount
            do {
                _ = try await store.upload(input) { _ in }
                XCTFail("An upload that cannot fit should fail before the first PUT.")
            } catch VideoTransferError.cloudStorage {}
            let after = await kv.writeCount
            XCTAssertEqual(after, writes)
        }
        for (bytes, count) in [(500 * 1024, 4), (total - 1, 4), (total, 3)] {
            await kv.limitUploads(entry, bytes: bytes, files: count)
            try await refused(files)
        }
        // Resume with one complete part, a damaged subtitle and a zero-byte entry.
        await kv.limitUploads(entry, bytes: total, files: 4)
        _ = try await kv.put(key: entry.partKey(0), contentType: "", body: XCTUnwrap(expected[entry.partKey(0)]))
        _ = try await kv.put(key: entry.sourceKey, contentType: "", body: Data([0]))
        _ = try await kv.put(key: entry.key, contentType: "", body: Data())
        let resumed = try await store.upload(files) { _ in }
        XCTAssertEqual(resumed, entry)
        let writes = await kv.writeCount
        XCTAssertEqual(writes, 6, "The valid part must not be resent.")
        let saved = await kv.bodies
        XCTAssertEqual(saved[entry.sourceKey], expected[entry.sourceKey])
        try await refused(source("A new translation."))
        let preserved = await kv.bodies
        XCTAssertEqual(saved, preserved)
    }

    @MainActor func testBookSyncShowUploadResumeAndReinstallKeepBothLibrariesConsistent() async throws {
        let fm = FileManager.default
        let folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Episode.mp4")
        let source = folder.appendingPathComponent("Episode.ja.srt")
        let translation = folder.appendingPathComponent("Episode.translated.srt")
        let notes = "1\n00:00:00,200 --> 00:00:02,800\nLocal notes"
        try Data(repeating: 4, count: BookSyncVideo.partBytes).write(to: video)
        let staging = folder.appendingPathComponent("Staging")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let partial = staging.appendingPathComponent("episode.mp4")
        try fm.copyItem(at: video, to: partial)
        for (url, suffix) in [(video, [1, 2, 3]), (partial, [0])] {
            let file = try FileHandle(forWritingTo: url)
            try file.seekToEnd()
            try file.write(contentsOf: Data(suffix.map(UInt8.init)))
            try file.close()
        }
        try Self.subtitles.write(to: source, atomically: true, encoding: .utf8)
        try notes.write(to: translation, atomically: true, encoding: .utf8)
        let original = VideoLibraryStore(directory: folder.appendingPathComponent("Original"))
        let added = await original.importURLs([video, source, translation])
        let movie = try XCTUnwrap(added)
        let files = try await original.transferSource(for: movie)
        let kv = MemoryVideoKV(), store = BookSyncVideoStore(transport: kv)
        let episode = VideoEpisode(show: "A Show", season: 2, episode: 14)
        let entry = try await store.upload(files, episode: episode) { _ in }
        try original.assignEpisode(entry, to: movie)
        XCTAssertEqual(VideoLibraryStore(directory: original.root).movies.first?.episodeInfo, episode)
        let listed = try await store.list()
        XCTAssertEqual(listed, [entry])
        XCTAssertEqual(listed.first?.episodeInfo, episode)

        let resumed = try await store.download(entry, to: staging) { _ in }
        let requested = await kv.downloadKeys
        XCTAssertEqual(requested, [entry.partKey(1)], "Resuming must skip completed parts and discard a torn tail.")
        let destination = VideoLibraryStore(directory: folder.appendingPathComponent("Destination"))
        try await destination.install(resumed) { true }
        let reopened = VideoLibraryStore(directory: destination.root)
        XCTAssertEqual(reopened.movies.first?.episodeInfo, episode)
        let local = try XCTUnwrap(reopened.movies.first)
        let track = try XCTUnwrap(reopened.track(for: local))
        let translations = try await reopened.translatedLines(for: local, track: track)
        XCTAssertEqual(translations[track.cues[0].id], "Local notes")
        let next = VideoEpisode(show: "Reassigned", season: 1, episode: 3)
        let changed = try await store.upload(files, episode: next) { _ in }
        XCTAssertEqual(entry.partKey(0), changed.partKey(0))
        try reopened.applyEpisodes([changed])
        XCTAssertEqual(VideoLibraryStore(directory: reopened.root).movies.first?.episodeInfo, next)
        let preserved = try reopened.resolve(local)
        XCTAssertEqual(try ContentHash.movie(at: preserved), movie.id)
        let bad = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: bad) }
        try fm.createDirectory(at: bad, withIntermediateDirectories: true)
        let badVideo = bad.appendingPathComponent("episode.mp4")
        try Data(repeating: 0, count: entry.bytes).write(to: badVideo)
        do {
            _ = try await store.download(entry, to: bad) { _ in }
            XCTFail("A corrupt previous attempt must never reach installation.")
        } catch VideoTransferError.invalid {}
        XCTAssertFalse(fm.fileExists(atPath: badVideo.path))
    }


    @MainActor func testBookSyncRepairsMissingMediaAfterDeviceRestoreWithoutLosingStudyData() async throws {
        let fm = FileManager.default
        let folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Library")
        let library = VideoLibraryStore(directory: root)
        let video = folder.appendingPathComponent("Episode.mp4")
        let source = folder.appendingPathComponent("Episode.ja.srt")
        let translation = folder.appendingPathComponent("Episode.translated.srt")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: video)
        try Self.subtitles.write(to: source, atomically: true, encoding: .utf8)
        let local = "1\n00:00:00,200 --> 00:00:02,800\nLocal notes"
        try local.write(to: translation, atomically: true, encoding: .utf8)
        let added = await library.importURLs([video, source, translation])
        let movie = try XCTUnwrap(added)
        library.update(movie.id) { $0.position = library.stamp(2.5) }
        let track = try XCTUnwrap(library.track(for: movie))
        let remote = "1\n00:00:00,200 --> 00:00:02,800\nEarlier notes"
        try remote.write(to: translation, atomically: true, encoding: .utf8)
        let entry = BookSyncVideo(id: movie.id, title: movie.title, container: "mp4", bytes: bytes.count,
                                  digest: ContentHash.data(bytes), japanese: ContentHash.text(Self.subtitles), translated: ContentHash.text(remote))
        let download = DownloadedVideo(entry: entry, video: video, source: source, translation: translation, track: track)
        try fm.removeItem(at: root.appendingPathComponent("Media"))
        let restored = VideoLibraryStore(directory: root)
        let missing = await VideoLibraryStore.missingCopies(in: restored.movies, root: root)
        XCTAssertEqual(missing, [movie.id])
        try await restored.install(download) { true }
        let reopened = VideoLibraryStore(directory: root)
        XCTAssertEqual(reopened.movies.map(\.id), [movie.id])
        XCTAssertEqual(try Data(contentsOf: reopened.resolve(movie)), bytes)
        XCTAssertEqual(reopened.state(for: movie).position.value, 2.5)
        let lines = try await reopened.translatedLines(for: movie, track: track)
        XCTAssertEqual(lines[track.cues[0].id], "Local notes")
        let remaining = await VideoLibraryStore.missingCopies(in: reopened.movies, root: root)
        XCTAssertTrue(remaining.isEmpty)
    }

    @MainActor func testBookSyncInstallRollsBackAllThreeFilesOnAccountChangeOrSnapshotFailure() async throws {
        let fm = FileManager.default
        let folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Library")
        let library = VideoLibraryStore(directory: root)
        let video = folder.appendingPathComponent("Episode.mp4")
        let source = folder.appendingPathComponent("Episode.ja.srt")
        let translation = folder.appendingPathComponent("Episode.translated.srt")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: video)
        try Self.subtitles.write(to: source, atomically: true, encoding: .utf8)
        let local = "1\n00:00:00,200 --> 00:00:02,800\nOriginal\n\n2\n00:00:03,400 --> 00:00:05,600\nKeep"
        try local.write(to: translation, atomically: true, encoding: .utf8)
        let added = await library.importURLs([video, source, translation])
        let movie = try XCTUnwrap(added)
        let track = try XCTUnwrap(library.track(for: movie))
        let original = try await library.translatedLines(for: movie, track: track)
        XCTAssertEqual(original.count, 2)
        library.remove(movie)

        let remote = "1\n00:00:00,200 --> 00:00:02,800\nUpdated"
        try remote.write(to: translation, atomically: true, encoding: .utf8)
        let entry = BookSyncVideo(id: movie.id, title: movie.title, container: "mp4", bytes: bytes.count,
                                  digest: ContentHash.data(bytes), japanese: ContentHash.text(Self.subtitles), translated: ContentHash.text(remote))
        let download = DownloadedVideo(entry: entry, video: video, source: source, translation: translation, track: track)
        func verifyRollback() async throws {
            XCTAssertTrue(library.movies.isEmpty)
            XCTAssertTrue(fm.fileExists(atPath: source.path))
            XCTAssertTrue(fm.fileExists(atPath: video.path))
            let retained = try await library.translatedLines(for: movie, track: track)
            XCTAssertEqual(retained, original)
        }
        var checks = 0
        do {
            try await library.install(download) { checks += 1; return checks == 1 }
            XCTFail("The account changed while preparing translations.")
        } catch is CancellationError {}
        try await verifyRollback()

        // Fail the final index write after the media and both tracks are in place.
        let index = root.appendingPathComponent("library.json")
        try fm.removeItem(at: index)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)
        do {
            try await library.install(download) { true }
            XCTFail("A failed index write must abort the entire install.")
        } catch is CocoaError {}
        try await verifyRollback()
        try fm.removeItem(at: index)
        try await library.install(download) { true }
        let reopened = VideoLibraryStore(directory: root)
        XCTAssertEqual(reopened.movies.first?.id, movie.id)
        let merged = try await reopened.translatedLines(for: movie, track: track)
        XCTAssertEqual(merged, [track.cues[0].id: "Updated", track.cues[1].id: "Keep"])
    }

    /// Uploads a small video with `japanese` and `translated` through Book Sync, installs it in a
    /// second library, and returns what each side shows: Japanese text and its translation.
    @MainActor private func throughBookSync(_ japanese: String, extension ext: String, translated: String)
        async throws -> (sent: [[String]], received: [[String]], cloud: MemoryVideoKV) {
        let fm = FileManager.default
        let folder = try Self.folder()
        defer { try? fm.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Episode.mp4")
        let source = folder.appendingPathComponent("Episode.ja." + ext)
        let translation = folder.appendingPathComponent("Episode.translated.srt")
        try Data([1, 2, 3]).write(to: video)
        try japanese.write(to: source, atomically: true, encoding: .utf8)
        try translated.write(to: translation, atomically: true, encoding: .utf8)
        func shown(_ library: VideoLibraryStore) async throws -> [[String]] {
            let movie = try XCTUnwrap(library.movies.first)
            let track = try XCTUnwrap(library.track(for: movie))
            let lines = try await library.translatedLines(for: movie, track: track)
            return track.cues.map { [$0.text, lines[$0.id] ?? ""] }
        }
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        await library.importURLs([video, source, translation])
        XCTAssertNil(library.error)
        let sent = try await shown(library)
        let cloud = MemoryVideoKV(), store = BookSyncVideoStore(transport: cloud)
        let upload = try await library.transferSource(for: XCTUnwrap(library.movies.first))
        let entry = try await store.upload(upload) { _ in }
        let download = try await store.download(entry, to: folder.appendingPathComponent("Staging")) { _ in }
        let other = VideoLibraryStore(directory: folder.appendingPathComponent("Other"))
        try await other.install(download) { true }
        return (sent, try await shown(other), cloud)
    }

    @MainActor func testBookSyncKeepsAPartialTranslationOfSimultaneousLines() async throws {
        let japanese = """
        1
        00:00:00,000 --> 00:00:05,000
        甲

        2
        00:00:00,000 --> 00:00:03,000
        乙

        3
        00:00:00,000 --> 00:00:03,000
        丙
        """
        // 丙 is line 2 in playback order, the number 乙 has in the file. A copy Hoshi wrote always
        // means playback order, so it is neither refused nor attached to 乙.
        let result = try await throughBookSync(japanese, extension: "srt", translated: "3\n00:00:00,000 --> 00:00:03,000\nThird")
        XCTAssertEqual(result.sent, [["乙", ""], ["丙", "Third"], ["甲", ""]])
        XCTAssertEqual(result.received, result.sent)
    }

    /// A movie can be larger than the memory the app may use. The second pass finds every part on
    /// the server already, so nothing between two reads waits for the network.
    @MainActor func testBookSyncReadsALargeVideoOnePartAtATime() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Large.mp4"), subtitle = folder.appendingPathComponent("Large.srt")
        // Sparse: it takes no room on disk, and reading it still fills memory.
        XCTAssertTrue(FileManager.default.createFile(atPath: video.path, contents: nil))
        let writer = try FileHandle(forWritingTo: video)
        try writer.truncate(atOffset: UInt64(16 * BookSyncVideo.partBytes))
        try writer.close()
        try Self.subtitles.write(to: subtitle, atomically: true, encoding: .utf8)
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        let added = await library.importURLs([video, subtitle], storage: .external)
        XCTAssertNil(library.error)
        let movie = try XCTUnwrap(library.movies.first { $0.id == added?.id })
        let track = try XCTUnwrap(library.track(for: movie))
        let source = VideoTransferSource(movie: movie, root: library.root, track: track, lines: [track.cues[0].id: "I like cats."])
        let cloud = BookSyncVideoStore(transport: MemoryVideoKV(keepsBodies: false))
        for pass in ["first upload", "repeated upload"] {
            let before = MemoryPeak.footprint(), peak = MemoryPeak()
            let entry = try await cloud.upload(source) { _ in }
            let used = peak.stop() - before
            XCTAssertEqual(entry.partCount, 16)
            print("Book Sync memory, \(pass): \(used / 1_048_576) MB above the start for \(entry.bytes / 1_048_576) MB")
            XCTAssertLessThan(used, 6 * BookSyncVideo.partBytes, "The \(pass) held the file in memory")
        }
    }

    @MainActor func testBookSyncUploadsLinesWithABlankLineInside() async throws {
        let ass = """
        [Events]
        Format: Start, End, Text
        Dialogue: 0:00:01.00,0:00:02.00,上\\N\\N下
        Dialogue: 0:00:03.00,0:00:04.00,次
        """
        let translated = "1\n00:00:01,000 --> 00:00:02,000\nUp and down\n\n2\n00:00:03,000 --> 00:00:04,000\nNext"
        let result = try await throughBookSync(ass, extension: "ass", translated: translated)
        XCTAssertEqual(result.sent, [["上\n\n下", "Up and down"], ["次", "Next"]])
        XCTAssertEqual(result.received, [["上\n下", "Up and down"], ["次", "Next"]], "An SRT cannot hold the gap, but it keeps every word")
    }

    /// A line of nothing but `{\an8}` is hidden, yet versions that show it still count it.
    @MainActor func testBookSyncNumbersLinesAroundOneHoldingOnlyTagsAsOlderVersionsDo() async throws {
        let srt = #"""
        1
        00:00:01,000 --> 00:00:02,000
        {\an8}上

        2
        00:00:03,000 --> 00:00:04,000
        {\an8}

        3
        00:00:05,000 --> 00:00:06,000
        下
        """#
        let translated = #"""
        1
        00:00:01,000 --> 00:00:02,000
        Up

        2
        00:00:03,000 --> 00:00:04,000
        {\an8}

        3
        00:00:05,000 --> 00:00:06,000
        Down
        """#
        func numbers(_ cloud: MemoryVideoKV, _ name: String) async throws -> [String] {
            let bodies = await cloud.bodies
            let file = try XCTUnwrap(bodies.first { $0.key.hasSuffix(name) }?.value)
            return String(decoding: file, as: UTF8.self).components(separatedBy: "\n").filter { Int($0) != nil }
        }
        let first = try await throughBookSync(srt, extension: "srt", translated: translated)
        XCTAssertEqual(first.sent, [["上", "Up"], ["下", "Down"]])
        XCTAssertEqual(first.received, first.sent)
        let original = try await numbers(first.cloud, "source.ja.srt")
        XCTAssertEqual(original, ["1", "2", "3"], "The Japanese file is sent as it is")
        let sent = try await numbers(first.cloud, "translation.translated.srt")
        XCTAssertEqual(sent, ["1", "3"])
        // A WebVTT original is written out again, without the hidden line.
        let second = try await throughBookSync("WEBVTT\n\n" + srt.replacingOccurrences(of: ",000", with: ".000"), extension: "vtt", translated: translated)
        XCTAssertEqual(second.received, first.sent)
        let rewritten = try await numbers(second.cloud, "translation.translated.srt")
        XCTAssertEqual(rewritten, ["1", "2"])

        // A translation saved for that line by a version that showed it does not block the upload.
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Episode.mp4"), subtitle = folder.appendingPathComponent("Episode.srt")
        try Data([1, 2, 3]).write(to: video)
        try srt.write(to: subtitle, atomically: true, encoding: .utf8)
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"))
        let added = await library.importURLs([video, subtitle])
        let movie = try XCTUnwrap(library.movies.first { $0.id == added?.id })
        let track = try XCTUnwrap(library.track(for: movie))
        let hidden = SubtitleCue(start: 3, end: 4, text: #"{\an8}"#, ordinal: 1)
        let source = VideoTransferSource(movie: movie, root: library.root, track: track, lines: [track.cues[0].id: "Up", hidden.id: "Tag"])
        _ = try await BookSyncVideoStore(transport: MemoryVideoKV()).upload(source) { _ in }
    }

    @MainActor func testSelectedVideoAndJapaneseTrackStayTogetherDespiteFilenames() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("Old.mp4")
        let new = root.appendingPathComponent("New.mp4")
        try await VideoTestClip.write(to: old, seconds: 2)
        try await VideoTestClip.write(to: new, seconds: 3)
        let store = VideoLibraryStore(directory: root.appendingPathComponent("Library"))
        let original = root.appendingPathComponent("Old.srt")
        try "1\n00:00:00,200 --> 00:00:01,500\n以前".write(to: original, atomically: true, encoding: .utf8)
        await store.importURLs([old, original])
        let previous = try XCTUnwrap(store.movies.first)
        let chosen = root.appendingPathComponent("Old.ja.srt")
        try Self.subtitles.write(to: chosen, atomically: true, encoding: .utf8)
        let sibling = root.appendingPathComponent("New.ja-SYNCED.srt")
        try "1\n00:00:00,200 --> 00:00:01,500\n別の字幕".write(to: sibling, atomically: true, encoding: .utf8)
        for urls in [[chosen, new], [new, chosen]] {
            store.requestedPlayback = nil
            await store.importURLs(urls, openForPlayback: true)
            XCTAssertNil(store.error)
            let selected = try XCTUnwrap(store.requestedPlayback?.movie)
            XCTAssertEqual(selected.title, "New")
            XCTAssertEqual(selected.subtitleName, chosen.lastPathComponent)
            XCTAssertEqual(try store.track(for: previous)?.cues.first?.text, "以前")
        }
        // A later translation must use the chosen Japanese timing, not the sibling.
        let translation = root.appendingPathComponent("New.translated.srt")
        try "1\n00:00:00,200 --> 00:00:02,800\nI like cats.".write(to: translation, atomically: true, encoding: .utf8)
        store.requestedPlayback = nil
        await store.importURLs([new, translation], openForPlayback: true)
        XCTAssertNil(store.error)
        let updated = try XCTUnwrap(store.requestedPlayback?.movie)
        XCTAssertEqual(updated.subtitleName, chosen.lastPathComponent)
        let track = try XCTUnwrap(store.track(for: updated))
        let lines = try await store.translatedLines(for: updated, track: track)
        XCTAssertEqual(lines[track.cues[0].id], "I like cats.")
    }

    /// Generated clips run everywhere. HOSHI_VIDEO_FIXTURES additionally exercises a
    /// selected local QA directory of video + Japanese + .translated.srt triples.
    @MainActor func testSelectedFilesAutoplayWithMatchingTranslations() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("Episode.mp4")
        let japanese = root.appendingPathComponent("different name.srt")
        let translated = root.appendingPathComponent("translated.srt")
        try await VideoTestClip.write(to: video, seconds: 8)
        try Self.subtitles.write(to: japanese, atomically: true, encoding: .utf8)
        try "1\n00:00:00,200 --> 00:00:02,800\nI like cats.\n\n2\n00:00:03,400 --> 00:00:05,600\nOff to school.".write(to: translated, atomically: true, encoding: .utf8)
        // The matching sibling is stale. Only the user's chosen Japanese track should be attached.
        try "1\n00:00:01,000 --> 00:00:03,000\n古い".write(to: root.appendingPathComponent("Episode.ja-SYNCED.srt"), atomically: true, encoding: .utf8)
        let library = VideoLibraryStore(directory: root.appendingPathComponent("Library"))
        for selection in [[video, translated, japanese], [japanese, video, translated], [translated, japanese, video],
                          [translated, video, japanese], [japanese, translated, video], [video, japanese, translated]] {
            library.requestedPlayback = nil
            await library.importURLs(selection, openForPlayback: true)
            XCTAssertNil(library.error)
            let selected = try XCTUnwrap(library.requestedPlayback?.movie)
            XCTAssertEqual(selected.subtitleName, japanese.lastPathComponent)
            let source = try XCTUnwrap(library.track(for: selected))
            let lines = try await library.translatedLines(for: selected, track: source)
            XCTAssertEqual(lines[source.cues[0].id], "I like cats.")
            XCTAssertEqual(lines[source.cues[1].id], "Off to school.")
        }
        XCTAssertEqual(library.movies.count, 1)
        library.requestedPlayback = nil
        let english = root.appendingPathComponent("English.srt")
        try FileManager.default.copyItem(at: translated, to: english)
        let poster = root.appendingPathComponent("poster.jpg")
        try Data([0xff, 0xd8, 0xff, 0xd9]).write(to: poster)
        let mixed = [english, video, poster, japanese]
        XCTAssertTrue(VideoOpenedFile.needsTranslationChoice([english, video, japanese]))
        XCTAssertTrue(VideoOpenedFile.needsTranslationChoice(mixed))
        XCTAssertFalse(VideoOpenedFile.needsTranslationChoice([translated, video, poster, japanese]))
        XCTAssertFalse(VideoOpenedFile.needsTranslationChoice(mixed + [root.appendingPathComponent("Other.mkv")]))
        XCTAssertFalse(VideoOpenedFile.needsTranslationChoice([poster, japanese, english]))
        await library.importURLs(mixed, openForPlayback: true, translation: english)
        XCTAssertEqual(library.movies.count, 1)
        XCTAssertEqual(library.requestedPlayback?.movie.subtitleName, japanese.lastPathComponent)
        library.requestedPlayback = nil
        try "1\n00:00:01,000 --> 00:00:03,000\nWrong".write(to: translated, atomically: true, encoding: .utf8)
        await library.importURLs([video, japanese, translated], openForPlayback: true)
        XCTAssertNil(library.requestedPlayback)
        XCTAssertNotNil(library.error)
        #if targetEnvironment(simulator)
        if let path = ProcessInfo.processInfo.environment["HOSHI_VIDEO_FIXTURES"] {
            let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
            let videos = files.filter(VideoOpenedFile.isVideo)
            XCTAssertFalse(videos.isEmpty)
            for file in videos {
                let stem = file.deletingPathExtension().lastPathComponent
                try await exerciseLocalMedia([try XCTUnwrap(SubtitleSelection.translationSidecar(for: stem, files: files)),
                                              file, try XCTUnwrap(SubtitleSelection.best(for: stem, files: files))])
            }
        }
        #endif
    }

    @MainActor private func exerciseLocalMedia(_ selection: [URL]) async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = VideoLibraryStore(directory: folder)
        await library.importURLs(selection, openForPlayback: true)
        XCTAssertNil(library.error)
        let movie = try XCTUnwrap(library.requestedPlayback?.movie)
        let track = try XCTUnwrap(library.track(for: movie))
        let lines = try await library.translatedLines(for: movie, track: track)
        XCTAssertFalse(lines.isEmpty)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }
        let playback = VideoPlaybackController()
        playback.draw(in: surface)
        playback.open(movie, store: library)
        defer { playback.close() }
        try await Self.wait(25, "decoded video, audio and timed text") {
            playback.hasVideo && playback.isPlaying && playback.time > 0.5 && playback.duration > 0
                && !playback.audioChoices.isEmpty && playback.track?.fingerprint == track.fingerprint
                && playback.displayedPictures >= 2 && playback.decodedAudioBlocks > 0
        }
        let cue = try XCTUnwrap(track.cues.last(where: { $0.start < playback.duration * 0.5 && lines[$0.id] != nil }))
        let before = playback.displayedPictures
        playback.seek(cue.start)
        try await Self.wait(15, "translated cue after seeking") {
            playback.hasVideo && playback.isPlaying && playback.displayedPictures > before && playback.displayedCues.contains(where: { lines[$0.id] != nil })
                && playback.time > cue.start + 0.25 && playback.time < cue.start + 5
        }
        print("Playback QA: \(selection[1].pathExtension), \(playback.videoSize), \(lines.count)/\(track.cues.count) translations, \(playback.displayedPictures) frames, \(playback.decodedAudioBlocks) audio blocks, seek \(cue.start) to \(playback.time)")
        XCTAssertNil(playback.error)
    }

    /// A generated clip or an isolated copy of the supplied MP4, already playing in a visible surface.
    @MainActor private func playing(seconds: Int, storage: VideoStorage = .copy, source: URL? = nil, host: UIView? = nil) async throws -> (playback: VideoPlaybackController, movie: LocalMovie, library: VideoLibraryStore) {
        let folder = try Self.folder()
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Clip").appendingPathExtension(source?.pathExtension ?? "mp4")
        if let source { try FileManager.default.copyItem(at: source, to: video) }
        else { try await VideoTestClip.write(to: video, seconds: seconds) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "video-tests-\(UUID().uuidString)"))
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"), defaults: defaults)
        let added = await library.importURLs([video], storage: storage)
        let movie = try XCTUnwrap(added)
        let playback = try await play(movie, in: library, host: host)
        return (playback, movie, library)
    }

    @MainActor private func play(_ movie: LocalMovie, in library: VideoLibraryStore, host: UIView? = nil) async throws -> VideoPlaybackController {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        (host ?? window).addSubview(surface)
        let playback = VideoPlaybackController()
        addTeardownBlock { @MainActor in
            playback.close()
            surface.removeFromSuperview()
            // Close enqueues the final statistics write. Let its serial queue
            // drain before the next teardown deletes this temporary library.
            _ = try? await playback.videoStudy.episodes.storageBytes()
        }
        playback.draw(in: surface)
        playback.open(movie, store: library)
        try await Self.wait(20, "playback to start") { playback.isPlaying && playback.time > 0.2 }
        return playback
    }

    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("VideoPlaybackTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor private static func wait(_ seconds: Double, _ what: String, file: StaticString = #filePath, line: UInt = #line,
                                        until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out waiting for \(what).", file: file, line: line); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

extension VideoPlaybackTests {
    func testProgressStripClearsBothBottomCornersInRotatedAndCompactWindows() {
        for size in [CGSize(width: 1158, height: 756), CGSize(width: 834, height: 1210),
                     CGSize(width: 360, height: 600)] {
            let margin = VideoProgressLayout.sideInset(size: size, corner: 30)
            XCTAssertGreaterThan(margin, 30)
            XCTAssertGreaterThanOrEqual(size.width - 2 * margin, size.width * 0.8)
            XCTAssertGreaterThanOrEqual(VideoProgressLayout.sideInset(size: size, corner: 0), 24)
        }
        XCTAssertEqual(VideoProgressLayout.sideInset(size: .zero, corner: 40), 0)
    }

    @MainActor func testTranslationRubyCentersAfterSpeakerPunctuation() throws {
        // Use Japanese shaping explicitly, even on an English-language simulator.
        // Core Text's string offsets alone don't expose this TextKit rendering error.
        for (prefix, base, reading) in [("（アキラ）", "包", "つつ"), ("（アキラ）", "私", "わたし"),
                                        ("", "諦", "あきら"), ("", "私", "わたし"), ("", "山", "やま"),
                                        ("一行目\n", "諦", "あきら"), ("一行目\n", "様", "さま")] {
            let source = SubtitleRubyContent(tokens: [
                RubyToken(surface: prefix, reading: nil, offset: 0),
                RubyToken(surface: base, reading: reading, offset: prefix.utf16.count),
                RubyToken(surface: "み", reading: nil, offset: prefix.utf16.count + 1)
            ], fontSize: 22, showFurigana: true)
            let text = NSMutableAttributedString(attributedString: source.attributedString())
            text.addAttribute(NSAttributedString.Key(kCTLanguageAttributeName as String), value: "ja",
                              range: NSRange(location: 0, length: text.length))
            // Isolate the annotated glyph and its reading by coloring the neighboring text.
            text.addAttribute(.foregroundColor, value: UIColor.green, range: NSRange(location: 0, length: prefix.utf16.count))
            text.addAttribute(.foregroundColor, value: UIColor.green, range: NSRange(location: text.length - 1, length: 1))
            let view = UITextView(usingTextLayoutManager: true)
            view.backgroundColor = .clear
            view.isEditable = false
            view.isScrollEnabled = false
            view.textContainer.lineFragmentPadding = 0
            view.textContainerInset = UIEdgeInsets(top: source.rubyInset, left: 0, bottom: 2, right: 0)
            view.attributedText = text
            view.frame = CGRect(x: 0, y: 0, width: 300, height: 90)
            view.layoutIfNeeded()

            let context = try XCTUnwrap(CGContext(data: nil, width: 600, height: 180, bitsPerComponent: 8,
                bytesPerRow: 2400, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.translateBy(x: 0, y: 180)
            context.scaleBy(x: 2, y: -2)
            view.layer.render(in: context)
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var glyph = IndexSet(), ruby = IndexSet()
            var firstRuby = 180, previousLine = -1
            for i in 0..<(600 * 180) {
                let red = Int(pixels[i * 4]), blue = Int(pixels[i * 4 + 2])
                if red > 230 && blue > 230 { glyph.insert(i % 600) }
                if red > 80 && blue - red > 6 {
                    ruby.insert(i % 600)
                    firstRuby = min(firstRuby, i / 600)
                }
                if i / 600 < 86 && red < 40 && pixels[i * 4 + 1] > 150 { previousLine = i / 600 }
            }
            if prefix.hasSuffix("\n") {
                XCTAssertGreaterThan(previousLine, 0)
                XCTAssertGreaterThanOrEqual(firstRuby - previousLine, 10, "Leave air between the previous line and the reading")
            }
            let glyphCenter = try XCTUnwrap(glyph.first) + XCTUnwrap(glyph.last)
            let rubyCenter = try XCTUnwrap(ruby.first) + XCTUnwrap(ruby.last)
            XCTAssertEqual(Double(glyphCenter) / 4, Double(rubyCenter) / 4, accuracy: 1.5, reading)
        }
    }

    /// Use real WebKit metrics. Counting code points misses ruby overhang and Japanese line breaking.
    @MainActor func testSubtitleWrapWithReadings() async throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let sample = "私も 直撃を食らっていたら\n危ないところでした"
        func page(in view: UIView) -> WKWebView? {
            view as? WKWebView ?? view.subviews.lazy.compactMap { page(in: $0) }.first
        }
        for (font, ruby, widths, text): (Double, Bool, [Int], String) in [
            (28, true, [672, 330, 311, 304, 364, 672], sample),
            (46, true, [672, 510, 440], sample),
            (28, false, [330, 304, 672], sample),
            (18, true, [224, 320], sample),
            // Here the base text scales while ruby stays at its 8px minimum.
            (20, true, [230, 320, 230], sample),
            (28, true, [292, 310, 324, 330, 350, 672], sample.replacingOccurrences(of: " ", with: "")),
            (28, true, [304, 330, 672], "私(わたし)も 直撃(ちょくげき)を食(く)らっていたら\n危(あぶ)ないところでした")
        ] {
            var selection: SubtitleWordSelection?
            let host = UIHostingController(rootView: TappableSubtitle(text: text, fontSize: font,
                showFurigana: ruby, onTap: { selection = $0 }))
            host.view.frame = CGRect(x: 0, y: 80, width: CGFloat(widths[0]), height: 480)
            window.addSubview(host.view)
            defer { host.view.removeFromSuperview() }
            for width in widths {
                host.view.frame.size.width = CGFloat(width)
                host.view.layoutIfNeeded()
                for _ in 0..<150 {
                    if let web = page(in: host.view),
                       // A resize updates innerWidth before the ResizeObserver has fitted the new caption.
                       (try? await web.evaluateJavaScript("!!document.querySelector('[data-char]') && innerWidth === \(width) && previousWidth === innerWidth && Math.abs(innerHeight - root.offsetHeight) <= 1") as? Bool) == true { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                let web = try XCTUnwrap(page(in: host.view))
                let result = try await web.evaluateJavaScript(#"""
                (()=>{
                    const rows = new Map();
                    for (const s of root.querySelectorAll('[data-char]')) {
                        if (!s.textContent.trim()) continue;
                        // Ruby and plain glyphs on a single baseline can differ by one
                        // WebKit layout unit and fall on opposite sides of a half pixel.
                        // Group subpixel drift before rounding coordinates for comparisons.
                        const bottom = s.getBoundingClientRect().bottom;
                        const y = [...rows.keys()].find(key => Math.abs(key - bottom) <= 1/32) ?? bottom;
                        rows.set(y, (rows.get(y) || '') + s.textContent);
                    }
                    const readings = [...root.querySelectorAll('rt')].map(s=>Math.round(s.getBoundingClientRect().top));
                    return {lines:[...rows.values()], bottoms:[...rows.keys()].map(Math.round), readings,
                            width:root.scrollWidth, size:parseFloat(getComputedStyle(root).fontSize),
                            natural:naturalWidth, compact:root.style.maxWidth !== '',
                            height:root.offsetHeight, view:innerWidth,
                            contained:[...root.querySelectorAll('[data-char],rt')].every(e=>{
                                const r=e.getBoundingClientRect();
                                return r.left >= 0 && r.right <= innerWidth && r.top >= 0 && r.bottom <= innerHeight + 1;
                            })};
                })()
                """#)
                let layout = try XCTUnwrap(result as? [String: Any])
                XCTAssertEqual(layout["view"] as? Int, width)
                XCTAssertEqual(layout["contained"] as? Bool, true, "\(width) pt at \(font)")
                let rows = try XCTUnwrap(layout["lines"] as? [String])
                XCTAssertEqual(rows.joined(), "私も直撃を食らっていたら危ないところでした")
                XCTAssertTrue(rows.contains { $0.contains("食らっていたら") }, "\(font), \(ruby), \(width) for \(text): \(rows)")
                XCTAssertLessThanOrEqual(rows.count, 3)
                XCTAssertGreaterThan(try XCTUnwrap(rows.map(\.count).min()), 2)
                let compact = layout["compact"] as? Bool == true
                if width == 230, font == 20, ruby {
                    XCTAssertEqual(rows.count, 2, "Fitted text and minimum-size ruby should keep both authored lines")
                }
                // The 18pt readability floor takes precedence over 87.5% at small sizes.
                let minimumScale = max(18 / font, 0.875)
                if width == 292, font == 28, ruby, !text.contains(" "),
                   let natural = layout["natural"] as? Double, natural * minimumScale <= Double(width - 9) {
                    XCTAssertEqual(rows.count, 2, "The shorter second line still fits after scaling the first")
                }
                if compact {
                    let natural = try XCTUnwrap(layout["natural"] as? Double)
                    XCTAssertLessThan(width, 360)
                    XCTAssertGreaterThan(natural * minimumScale, Double(width - 25))
                    XCTAssertLessThanOrEqual(natural * minimumScale, Double(width - 9))
                    XCTAssertEqual(rows.count, 2, "Using the compact inset should save a line at \(width) pt, natural \(natural), \(rows)")
                }
                XCTAssertLessThanOrEqual(try XCTUnwrap(layout["width"] as? Int), width - (compact ? 7 : 23))
                let size = try XCTUnwrap(layout["size"] as? Double)
                XCTAssertGreaterThanOrEqual(size, max(18, font * 0.875) - 0.01)
                XCTAssertLessThanOrEqual(size, font)
                if width == 672 || width == 330 {
                    XCTAssertEqual(rows.count, 2)
                    if width == 672 { XCTAssertEqual(size, font) }
                }
                let height = try XCTUnwrap(layout["height"] as? Double)
                XCTAssertLessThanOrEqual(height, Double(rows.count) * size * (ruby ? 1.89 : 1.3) + 7)
                let readings = try XCTUnwrap(layout["readings"] as? [Int])
                XCTAssertEqual(readings.isEmpty, !ruby)
                let bottoms = try XCTUnwrap(layout["bottoms"] as? [Int])
                for top in readings {
                    XCTAssertGreaterThanOrEqual(top, 0)
                    XCTAssertFalse(bottoms.contains { $0 > top && Double($0 - top) < size })
                }
                if font == 28 && [304, 330].contains(width) {
                    func tap(_ character: String) async throws -> SubtitleWordSelection {
                        selection = nil
                        let offset = (text as NSString).range(of: character).location
                        _ = try await web.evaluateJavaScript("root.querySelector('[data-char=\"\(offset)\"]').click()")
                        for _ in 0..<50 where selection == nil { try await Task.sleep(for: .milliseconds(10)) }
                        let hit = try XCTUnwrap(selection)
                        XCTAssertEqual(hit.tap.offset, offset)
                        return hit
                    }
                    let hit = try await tap("食")
                    let marked = await hit.highlight(hit.tap.endOffset(matched: "食らっていたら"))
                    XCTAssertTrue(marked)
                    let highlight = try await web.evaluateJavaScript(#"[...root.querySelectorAll('.selected')].map(s=>s.textContent).join('')"#)
                    XCTAssertEqual(highlight as? String, "食らっていたら")
                    let continuous = try await web.evaluateJavaScript("""
                    (() => {
                        const marks = root.querySelectorAll('#word-highlight span');
                        if (marks.length !== 1) return false;
                        const r = marks[0].getBoundingClientRect();
                        const bases = [...root.querySelectorAll('[data-char].selected')];
                        const glyphs = bases.map(b => b.getBoundingClientRect());
                        return Math.abs(r.left - glyphs[0].left) < 1 && Math.abs(r.right - glyphs.at(-1).right) < 1
                            && glyphs.every(g => g.top >= r.top - 1 && g.bottom <= r.bottom + 1)
                            && bases.every(b => getComputedStyle(b).backgroundColor === 'rgba(0, 0, 0, 0)')
                            && getComputedStyle(marks[0]).pointerEvents === 'none';
                    })()
                    """)
                    XCTAssertEqual(continuous as? Bool, true, "\(width) pt, ruby \(ruby), \(text)")
                    if width == 330 && text == sample {
                        // Force a word longer than the viewport, then widen it again without
                        // another tap. A wrap must not paint unrelated characters between rows.
                        let resized = try await web.callAsyncJavaScript("""
                        async function resize(width) {
                            root.style.maxWidth = width;
                            await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
                            const marks = [...root.querySelectorAll('#word-highlight span')].map(s=>s.getBoundingClientRect());
                            const glyphs = [...root.querySelectorAll('[data-char].selected')].map(s=>s.getBoundingClientRect());
                            const rows = new Set(glyphs.map(r=>Math.round(r.bottom)));
                            return rows.size === marks.length && glyphs.every(g => marks.some(r =>
                                Math.abs(r.bottom-g.bottom) < 1 && Math.abs(r.top-g.top) < 1 &&
                                r.left <= g.left + 1 && r.right >= g.right - 1)) ? marks.length : 0;
                        }
                        return (await resize('5em')) > 1 && (await resize('')) === 1;
                        """, in: nil, contentWorld: .page)
                        XCTAssertEqual(resized as? Bool, true, "Keep each selected row aligned after reflow")
                    }
                    let next = try await tap("危")
                    XCTAssertEqual(next.tap.precedingText, "")
                    let stale = await hit.highlight(hit.tap.endOffset(matched: "食らっていたら"))
                    XCTAssertFalse(stale)
                    let changed = await next.highlight(next.tap.endOffset(matched: "危ない"))
                    XCTAssertTrue(changed)
                    let selectionText = try await web.evaluateJavaScript("[...root.querySelectorAll('.selected')].map(s=>s.textContent).join('')")
                    XCTAssertEqual(selectionText as? String, "危ない")
                    let cleared = try await web.evaluateJavaScript("window.clearSubtitleSelection(selectionRequest) && !root.querySelector('.selected, #word-highlight span')")
                    XCTAssertEqual(cleared as? Bool, true)
                    let late = await next.highlight(next.tap.endOffset(matched: "危ない"))
                    XCTAssertFalse(late, "A late dictionary reply must not paint after dismissal")
                }
            }
        }
    }
}

/// Same instance layout as VLCMediaPlayer. Observe calls, then run the real
/// commands, so the test still exercises decoding and the visible surface.
private nonisolated final class ReplayCommandsPlayer: VLCMediaPlayer, @unchecked Sendable {
    @MainActor static var commands: [String] = []
    @MainActor static var targets: [Int32] = []

    override var time: VLCTime {
        get { super.time }
        set {
            if Thread.isMainThread {
                let target = newValue.intValue
                MainActor.assumeIsolated { Self.targets.append(target) }
            }
            super.time = newValue
        }
    }

    override func play() {
        if Thread.isMainThread { MainActor.assumeIsolated { Self.commands.append("play") } }
        super.play()
    }

    override func pause() {
        if Thread.isMainThread { MainActor.assumeIsolated { Self.commands.append("pause") } }
        super.pause()
    }
}

/// Keep the actual paused decoder and its old clock while ignoring a play request.
private nonisolated final class IgnoredCommandsPlayer: VLCMediaPlayer, @unchecked Sendable {
    override func play() {}
    override var time: VLCTime {
        get { super.time }
        set {}
    }
}

/// What VLC sometimes does by itself: a player that was stopped and never says so.
private nonisolated final class StuckPlayer: VLCMediaPlayer, @unchecked Sendable {
    override var state: VLCMediaPlayerState { .stopping }
}

/// A library account held in memory. Like the sync server, it reports each body's SHA-256.
actor MemoryVideoKV: HttpSyncKvTransport {
    private(set) var bodies: [String: Data] = [:]
    private var etags: [String: String] = [:]
    private var offline = false
    private var slow = false
    private var delayNextWrite = false
    private(set) var readKeys = [String]()
    var readCount: Int { readKeys.count }
    private var brokenReads = Set<String>()
    private var revoked = false
    func revokeAccess() { revoked = true }
    private var sizes = [String: Int]()
    func failRead(_ key: String) { brokenReads.insert(key) }
    func recoverReads() { brokenReads.removeAll() }
    func listSize(_ size: Int, for key: String) { sizes[key] = size }
    func listETag(_ etag: String, for key: String) { etags[key] = etag }
    private(set) var writeCount = 0
    func setOffline(_ value: Bool) { offline = value }
    func slowList() { slow = true }
    func slowWrite() { delayNextWrite = true }
    private let keepsBodies: Bool
    private var quota: (entry: BookSyncVideo, bytes: Int, files: Int)?
    func limitUploads(_ entry: BookSyncVideo, bytes: Int, files: Int) { quota = (entry, bytes, files) }
    init(keepsBodies: Bool = true) { self.keepsBodies = keepsBodies }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        if offline { throw URLError(.notConnectedToInternet) }
        writeCount += 1
        if delayNextWrite {
            delayNextWrite = false
            try await Task.sleep(for: .milliseconds(150))
        }
        if revoked { throw HttpSyncError("Unauthorized", statusCode: 401) }
        let etag = "sha256:" + ContentHash.data(body)
        etags[key] = etag
        if keepsBodies { bodies[key] = body }
        return .init(key: key, lastModified: "", etag: etag, size: body.count)
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL))
    }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        readKeys.append(key)
        if revoked { throw HttpSyncError("Unauthorized", statusCode: 401) }
        if brokenReads.contains(key) { throw URLError(.badServerResponse) }
        return bodies[key].map { .init(body: $0, contentType: "", lastModified: "", etag: "sha256:" + ContentHash.data($0)) }
    }
    private(set) var downloadKeys = [String]()
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? {
        downloadKeys.append(key)
        guard let body = bodies[key] else { return nil }
        try body.write(to: targetURL)
        return .init(contentType: "", lastModified: "", etag: "sha256:" + ContentHash.data(body))
    }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList {
        if offline { throw URLError(.notConnectedToInternet) }
        if slow { await Task { try? await Task.sleep(for: .milliseconds(600)) }.value }
        var storage: HttpSyncKvList.Storage?
        if let quota, prefix == BookSyncVideo.directory(quota.entry.id), cursor == nil {
            storage = .init(usedBytes: bodies.values.reduce(0) { $0 + $1.count }, limitBytes: quota.bytes,
                            usedFiles: bodies.count, limitFiles: quota.files, entryBytes: bodies[quota.entry.key]?.count)
        }
        return .init(keys: etags.filter { $0.key.hasPrefix(prefix ?? "") }
            .map { .init(key: $0.key, lastModified: "", etag: $0.value, size: sizes[$0.key] ?? bodies[$0.key]?.count) },
                     storage: storage)
    }
    func delete(key: String) async throws { bodies[key] = nil; etags[key] = nil }
}

/// The most memory the process holds while a block runs, sampled from a thread of its own: the
/// system's own peak covers the whole life of the process.
private nonisolated final class MemoryPeak: @unchecked Sendable {
    private let lock = NSLock(), done = DispatchSemaphore(value: 0)
    private var highest = 0, running = true
    init() {
        let sampler = Thread { [self] in
            while lock.withLock({ highest = max(highest, Self.footprint()); return running }) { usleep(1000) }
            done.signal()
        }
        sampler.qualityOfService = .userInteractive // the test waits for it
        sampler.start()
    }
    func stop() -> Int {
        lock.withLock { running = false }
        done.wait()
        return highest
    }
    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}

/// Metadata only. No decoder, playback, Keychain access or live server.
nonisolated final class VideoPositionSyncTests: XCTestCase {
    @MainActor private final class Account {
        var current: HttpSyncConfig? = HttpSyncConfig(baseURL: "https://library.invalid", token: "first")
    }
    private let id = String(repeating: "a", count: 64)
    private func key(_ writer: Character) -> String {
        "sync/maps/video-progress/v1/" + id + "/" + String(repeating: writer, count: 32) + ".json"
    }
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data().write(to: media.appendingPathComponent(id + ".mkv"))
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    @MainActor private func make(_ root: URL, _ account: Account, _ kv: MemoryVideoKV) -> VideoLibraryStore {
        VideoLibraryStore(directory: root, progressSync: VideoProgressSync(connection: { account.current }, transport: { _ in kv }))
    }
    private func seed(_ kv: MemoryVideoKV, _ writer: Character, _ point: VideoProgress) async throws {
        _ = try await kv.put(key: key(writer), contentType: "application/json", body: JSONEncoder().encode(point))
    }

    @MainActor func testRevokedAccessStopsVideoProgressReadsForEveryMovie() async throws {
        let account = Account(), kv = MemoryVideoKV(), root = try folder()
        let other = String(repeating: "b", count: 64)
        try Data().write(to: root.appendingPathComponent("Media/\(other).mkv"))
        let library = make(root, account, kv)
        let config = try XCTUnwrap(account.current)
        XCTAssertEqual(library.movies.count, 2)
        let point = VideoProgress(positionMs: 5000, durationMs: 10000, updatedAtMs: 1000)
        for movie in [id, other] {
            let path = VideoProgress.prefix + movie + "/" + String(repeating: "c", count: 32) + ".json"
            _ = try await kv.put(key: path, contentType: "application/json", body: JSONEncoder().encode(point))
        }
        await kv.revokeAccess()
        let failures = await library.progressSync.reconcile(library, config: config)
        let reads = await kv.readCount
        XCTAssertFalse(failures.isEmpty)
        XCTAssertEqual(reads, 1)
    }

    @MainActor func testRevokedPauseFlushStopsQueuedWritesAndKeepsPositionForReconnect() async throws {
        let account = Account(), kv = MemoryVideoKV(), config = try XCTUnwrap(account.current)
        let sync = VideoProgressSync(connection: { account.current }, transport: { _ in kv }, onUnauthorized: {
            XCTAssertEqual($0, config)
            account.current = nil
        })
        let library = VideoLibraryStore(directory: try folder(), progressSync: sync)
        library.savePosition(42, duration: 200, id: id)
        await kv.revokeAccess()
        let pause = try XCTUnwrap(sync.flush(library, id: id))
        let background = try XCTUnwrap(sync.flush(library, id: id))
        await pause.value
        await background.value
        let writes = await kv.writeCount
        XCTAssertEqual(writes, 1)
        XCTAssertNil(sync.config)
        XCTAssertEqual(library.progressJournal.pending[config.account]?[id]?.positionMs, 42000)
    }

    @MainActor func testFirstOpenUsesNewestValidRemoteWithoutEchoAndCachesIt() async throws {
        let account = Account(), kv = MemoryVideoKV(), root = try folder()
        let library = make(root, account, kv)
        library.update(id) { $0.delay = library.stamp(-2.5) }
        let point = VideoProgress(positionMs: 783599, durationMs: 1470143, updatedAtMs: 1794096417000)
        try await seed(kv, "b", point)
        try await seed(kv, "c", .init(positionMs: 890000, durationMs: 1470143, updatedAtMs: 1794096416999))
        try await seed(kv, "d", .init(positionMs: 900, durationMs: 800, updatedAtMs: 1794096417001))
        _ = try await kv.put(key: key("e"), contentType: "application/json", body: Data(repeating: 1, count: 4097))
        _ = try await kv.put(key: key("f"), contentType: "application/json", body: Data("{".utf8))
        _ = try await kv.put(key: key("Z"), contentType: "application/json", body: Data("{".utf8))
        await library.progressSync.beforeOpening(library, id: id)
        let state = try XCTUnwrap(library.states[id])
        XCTAssertEqual(VideoProgress.saved(state), point)
        XCTAssertEqual(state.delay.value, -2.5)
        XCTAssertEqual(VideoPlaybackController.openTime(state, recovering: 30), 783.599)
        let reads = await kv.readCount
        XCTAssertEqual(reads, 4)
        await library.progressSync.refresh(library)
        let after = await kv.readCount, writes = await kv.writeCount
        XCTAssertEqual(after, reads)
        XCTAssertEqual(writes, 6)
        let reloaded = make(root, account, kv)
        XCTAssertEqual(reloaded.states[id], state)
        XCTAssertTrue(reloaded.progressJournal.pending.isEmpty)
        XCTAssertFalse(httpNeedsFullReconcile(key("b")))
    }

    @MainActor func testOfflineCheckpointSurvivesRestartAndARewindBeatsLongerEarlierSave() async throws {
        let account = Account(), kv = MemoryVideoKV(), root = try folder()
        let first = make(root, account, kv)
        let config = try XCTUnwrap(account.current)
        let stamp = Date(timeIntervalSince1970: 1794096417)
        first.savePosition(72, duration: 200, id: id, now: stamp)
        await kv.setOffline(true)
        let failures = await first.progressSync.reconcile(first, config: config)
        XCTAssertFalse(failures.isEmpty)
        let second = make(root, account, kv)
        XCTAssertEqual(second.progressJournal.pending[config.account]?[id]?.positionMs, 72000)
        await kv.setOffline(false)
        try await seed(kv, "c", .init(positionMs: 120000, durationMs: 200000, updatedAtMs: 1794096416999))
        await second.progressSync.refresh(second)
        let own = VideoProgress.prefix + id + "/" + second.progressWriter + ".json"
        let body = await kv.bodies[own]
        XCTAssertEqual(try JSONDecoder().decode(VideoProgress.self, from: XCTUnwrap(body)).positionMs, 72000)
        XCTAssertNil(second.progressJournal.pending[config.account]?[id])
        try await seed(kv, "c", .init(positionMs: 0, durationMs: 200000, updatedAtMs: 1794096417001))
        await second.progressSync.refresh(second)
        XCTAssertEqual(second.states[id]?.position.value, 0)
        second.savePosition(0.5, duration: 200, id: id, now: stamp)
        let pending = try XCTUnwrap(second.progressJournal.pending[config.account]?[id])
        XCTAssertEqual(pending.updatedAtMs, 1794096417002)
        XCTAssertEqual(VideoPlaybackController.openTime(try XCTUnwrap(second.states[id]), recovering: 0.4), 0.4)
        try second.acknowledgeProgress(.init(positionMs: 72000, durationMs: 200000, updatedAtMs: 1794096417000), id: id, account: config.account)
        XCTAssertEqual(second.progressJournal.pending[config.account]?[id], pending)
    }

    @MainActor func testAFirstConnectionPreservesLocalTimestampAndAccountSwitchIsIsolated() async throws {
        let account = Account(), kv = MemoryVideoKV(), root = try folder()
        let a = try XCTUnwrap(account.current)
        let b = HttpSyncConfig(baseURL: a.baseURL, token: "second", generation: 1)
        let library = make(root, account, kv)
        account.current = nil
        library.savePosition(45, duration: 180, id: id, now: Date(timeIntervalSince1970: 8000))
        account.current = a
        await library.progressSync.refresh(library)
        let own = VideoProgress.prefix + id + "/" + library.progressWriter + ".json"
        let bytes = await kv.bodies[own]
        XCTAssertEqual(try JSONDecoder().decode(VideoProgress.self, from: XCTUnwrap(bytes)).updatedAtMs, 8000000)
        account.current = nil
        library.savePosition(70, duration: 180, id: id, now: Date(timeIntervalSince1970: 9000))
        account.current = b
        let otherKV = MemoryVideoKV()
        let switched = make(root, account, otherKV)
        try await seed(otherKV, "c", .init(positionMs: 5000, durationMs: 180000, updatedAtMs: 100))
        await switched.progressSync.refresh(switched)
        XCTAssertEqual(switched.states[id]?.position.value, 5)
        let writes = await otherKV.writeCount
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(switched.progressJournal.pending[a.account]?[id]?.positionMs, 70000)
        account.current = a
        let restored = make(root, account, kv)
        await restored.progressSync.refresh(restored)
        XCTAssertEqual(restored.states[id]?.position.value, 70)
        let published = await kv.bodies[own]
        XCTAssertEqual(try JSONDecoder().decode(VideoProgress.self, from: XCTUnwrap(published)).positionMs, 70000)
    }

    @MainActor func testEmptyAccountNeverOpensOrPublishesAnotherLibrarysPosition() async throws {
        let a = Account(), root = try folder(), kv = MemoryVideoKV()
        let library = make(root, a, kv)
        let original = try XCTUnwrap(a.current)
        let movie = try XCTUnwrap(library.movies.first)
        library.savePosition(145, duration: 180, id: id)
        await library.progressSync.refresh(library)
        let other = HttpSyncConfig(baseURL: original.baseURL, token: "second", generation: 1)
        a.current = other
        // Check the library row *before* a network response and the restored paused frame.
        XCTAssertEqual(library.state(for: movie).position.value, 0)
        XCTAssertEqual(VideoPlaybackController.openTime(library.state(for: movie), recovering: 145), 0)
        let empty = MemoryVideoKV(), switched = make(root, a, empty)
        await switched.progressSync.beforeOpening(switched, id: id)
        XCTAssertEqual(VideoProgress.resumeTime(switched.state(for: movie)), 0)
        let writes = await empty.writeCount
        XCTAssertEqual(writes, 0)
        switched.savePosition(5, duration: 180, id: id)
        await switched.progressSync.refresh(switched)
        let own = VideoProgress.prefix + id + "/" + switched.progressWriter + ".json"
        let body = await empty.bodies[own]
        XCTAssertEqual(try JSONDecoder().decode(VideoProgress.self, from: XCTUnwrap(body)).positionMs, 5000)
        a.current = original
        let offline = make(root, a, kv)
        await kv.setOffline(true)
        await offline.progressSync.beforeOpening(offline, id: id)
        XCTAssertEqual(offline.state(for: movie).position.value, 145)
        XCTAssertEqual(VideoPlaybackController.openTime(offline.state(for: movie), recovering: 5), 145)
        a.current = other
        XCTAssertEqual(offline.state(for: movie).position.value, 5)
    }

    @MainActor func testOfflineAccountSwitchRestoresPendingSeekFromTheRightLibrary() async throws {
        let account = Account(), kv = MemoryVideoKV(), root = try folder()
        let first = make(root, account, kv)
        let movie = try XCTUnwrap(first.movies.first)
        let a = try XCTUnwrap(account.current)
        first.savePosition(78, duration: 180, id: id)
        account.current = HttpSyncConfig(baseURL: a.baseURL, token: "second", generation: 1)
        let second = make(root, account, kv)
        await kv.setOffline(true)
        await second.progressSync.beforeOpening(second, id: id)
        XCTAssertEqual(second.state(for: movie).position.value, 0)
        second.savePosition(4, duration: 180, id: id)
        account.current = a
        let reloaded = make(root, account, kv)
        XCTAssertEqual(reloaded.state(for: movie).position.value, 78)
        await kv.setOffline(false)
        await reloaded.progressSync.refresh(reloaded)
        let own = VideoProgress.prefix + id + "/" + reloaded.progressWriter + ".json"
        let body = await kv.bodies[own]
        XCTAssertEqual(try JSONDecoder().decode(VideoProgress.self, from: XCTUnwrap(body)).positionMs, 78000)
    }


    @MainActor func testAnEarlierPutCannotReplaceALaterSeek() async throws {
        let kv = MemoryVideoKV(), account = Account(), library = make(try folder(), account, kv)
        let config = try XCTUnwrap(account.current)
        library.savePosition(70, duration: 200, id: id)
        await kv.slowWrite()
        let initial = Task { await library.progressSync.refresh(library) }
        for _ in 0..<50 {
            if await kv.writeCount > 0 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        library.savePosition(0, duration: 200, id: id)
        await library.progressSync.refresh(library)
        await initial.value
        let own = VideoProgress.prefix + id + "/" + library.progressWriter + ".json"
        let body = await kv.bodies[own], writes = await kv.writeCount
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(try JSONDecoder().decode(VideoProgress.self, from: XCTUnwrap(body)).positionMs, 0)
        XCTAssertNil(library.progressJournal.pending[config.account]?[id])
    }

    @MainActor func testOpeningDeadlineWorksEvenWhenTransportIgnoresCancellation() async throws {
        let kv = MemoryVideoKV(), account = Account(), library = make(try folder(), account, kv)
        await kv.slowList()
        let start = ContinuousClock.now
        await library.progressSync.beforeOpening(library, id: id, budget: .milliseconds(40))
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(400))
    }
}

/// Exercise the same persistent queue the two video screens share. A synchronous
/// main-actor turn lets us test cancellation and relaunch before a request is sent.
nonisolated final class VideoTransferQueueTests: XCTestCase {
    @MainActor private final class Account {
        var current = HttpSyncConfig(baseURL: "https://library.invalid", token: "queue-private-credential")
        let kv = MemoryVideoKV()
        func queue() -> VideoTransfers {
            VideoTransfers(connection: { self.current }, clientFor: { _, _ in self.kv })
        }
    }

    private func clip(_ digit: Character) -> BookSyncVideo {
        let key = String(repeating: digit, count: 64)
        return BookSyncVideo(id: key, title: "Show-e\(digit)", container: "mp4", bytes: 123,
                             digest: key, japanese: key, translated: key)
    }

    @MainActor private func library() throws -> VideoLibraryStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return VideoLibraryStore(directory: root)
    }

    @MainActor func testFailedBonusHistoryDoesNotHideNextSeason() async throws {
        let account = Account(), library = try library(), queue = account.queue()
        account.current = HttpSyncConfig(baseURL: account.current.baseURL, token: UUID().uuidString)
        var finale = clip("1"), premiere = clip("2"), credits = clip("3")
        finale.show = "Haikyuu"; finale.season = 1; finale.episode = 25
        premiere.show = "Haikyuu"; premiere.season = 2; premiere.episode = 1
        credits.show = "Haikyuu"; credits.season = 1
        let items = [finale, premiere, credits]
        let kv = account.kv
        for item in items {
            _ = try await kv.put(key: item.key, contentType: "application/json", body: JSONEncoder().encode(item))
        }
        func key(_ item: BookSyncVideo) -> String {
            VideoProgress.prefix + item.id + "/" + String(repeating: "a", count: 32) + ".json"
        }
        let done = VideoProgress(positionMs: 100_000, durationMs: 100_000, updatedAtMs: 1)
        for item in [finale, credits] {
            _ = try await kv.put(key: key(item), contentType: "application/json", body: JSONEncoder().encode(done))
        }
        await kv.failRead(key(credits))
        await queue.refresh(library)
        XCTAssertEqual(queue.suggestion(in: items, installed: [], library: library)?.id, premiere.id)
        XCTAssertNil(queue.suggestion(in: [credits], installed: [], library: library))
    }

    @MainActor func testPartialHistorySuppressesOnlyAffectedShowAndRetriesAfterOutage() async throws {
        let account = Account(), library = try library(), queue = account.queue()
        account.current = HttpSyncConfig(baseURL: account.current.baseURL, token: UUID().uuidString)
        let kv = account.kv
        var earlier = clip("1"), current = clip("2"), other = clip("3")
        earlier.show = "Show"; earlier.episode = 12
        current.show = "Show"; current.episode = 13
        other.show = "Other"; other.episode = 1
        for item in [earlier, current, other] {
            _ = try await kv.put(key: item.key, contentType: "application/json", body: JSONEncoder().encode(item))
        }
        let point = VideoProgress(positionMs: 15_000, durationMs: 100_000, updatedAtMs: 100)
        func key(_ item: BookSyncVideo) -> String {
            VideoProgress.prefix + item.id + "/" + String(repeating: "a", count: 32) + ".json"
        }
        for item in [earlier, current, other] {
            _ = try await kv.put(key: key(item), contentType: "application/json", body: JSONEncoder().encode(point))
        }
        await kv.failRead(key(current))
        await queue.refresh(library)
        XCTAssertTrue(queue.loaded)
        XCTAssertEqual(queue.remote.count, 3)
        XCTAssertNil(queue.suggestion(in: [earlier, current], installed: [], library: library))
        XCTAssertEqual(queue.suggestion(in: [other], installed: [], library: library)?.id, other.id)
        await kv.recoverReads()
        await queue.refresh(library)
        XCTAssertEqual(queue.suggestion(in: [earlier, current], installed: [], library: library)?.id, current.id)
        await kv.setOffline(true)
        await queue.refresh(library)
        XCTAssertFalse(queue.historyReady)
        XCTAssertNotNil(queue.listingError)
        XCTAssertEqual(queue.remote.count, 3)
        XCTAssertNil(queue.suggestion(in: [earlier, current], installed: [], library: library))
        await kv.setOffline(false)
        await queue.refresh(library)
        XCTAssertTrue(queue.historyReady)
        XCTAssertNil(queue.listingError)
        XCTAssertEqual(queue.suggestion(in: [earlier, current], installed: [], library: library)?.id, current.id)
    }

    @MainActor func testQueueDeduplicatesRestoresAndCancelsWithoutPlayback() throws {
        let account = Account(), library = try library()
        let queue = account.queue()
        queue.connect(library)
        let a = clip("1"), b = clip("2")
        for item in [a, a, b] { queue.enqueue(.download(item), in: library) }
        XCTAssertEqual(queue.jobs.map(\.movieID), [a.id, b.id])
        let index = library.root.appendingPathComponent("BookSyncDownloads/queue.json")
        let bytes = try Data(contentsOf: index)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(account.current.token))
        let restored = account.queue()
        restored.connect(library)
        XCTAssertEqual(queue.jobs.map(\.id), restored.jobs.map(\.id))
        restored.cancel(try XCTUnwrap(restored.jobs.first), in: library)
        XCTAssertEqual(restored.jobs.map(\.movieID), [b.id])
        restored.cancel(try XCTUnwrap(restored.jobs.first), in: library)
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))
        XCTAssertNil(library.requestedPlayback)
        for job in queue.jobs { queue.cancel(job, in: library) }
    }

    /// A lost connection dropped the download and everything it had, and the rest of the queue with it.
    @MainActor func testInterruptedDownloadsKeepTheirPartsAndGoOn() async throws {
        let account = Account(), library = try library(), queue = account.queue(), a = clip("5"), b = clip("6")
        func settled(_ reads: Int) async throws {
            for _ in 0..<300 {
                if await account.kv.readCount == reads, queue.waiting.count == queue.jobs.count { return }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        for item in [a, b] { await account.kv.failRead(item.sourceKey) }
        queue.connect(library)
        for item in [a, b] { queue.enqueue(.download(item), in: library) }
        let folder = library.root.appendingPathComponent("BookSyncDownloads")
        let parts = folder.appendingPathComponent(try XCTUnwrap(queue.jobs.first).id.uuidString)
        try await settled(2)
        XCTAssertEqual(queue.waiting, Set(queue.jobs.map(\.id)), "each was tried once, and then it stops")
        XCTAssertEqual(Set(queue.jobs.map(\.movieID)), [a.id, b.id])
        XCTAssertEqual(Set(queue.failures.keys), [a.id, b.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: parts.path), "finished parts stay")
        let reopened = account.queue()
        let saved = try JSONDecoder().decode([[String: SavedValue]].self, from: Data(contentsOf: folder.appendingPathComponent("queue.json")))
        XCTAssertEqual(saved.count, 2, "they survive closing the app")
        XCTAssertTrue(reopened.jobs.isEmpty)

        queue.connect(library) // the app came back to the front
        try await settled(4)
        XCTAssertEqual(queue.waiting.count, 2)
        // The server answers again, without these episodes. That is final.
        await account.kv.recoverReads()
        queue.resume(library)
        for _ in 0..<300 where !queue.jobs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertTrue(queue.waiting.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: parts.path))
    }

    private struct SavedValue: Decodable { init(from decoder: Decoder) throws {} }

    @MainActor func testRestoredQueueSkipsInstalledVideoButStillRepairsMissingMedia() async throws {
        let account = Account(), first = try library(), item = clip("3")
        let queue = account.queue()
        queue.connect(first)
        queue.enqueue(.download(item), in: first)
        let index = first.root.appendingPathComponent("BookSyncDownloads/queue.json")
        let saved = try Data(contentsOf: index)
        queue.cancel(try XCTUnwrap(queue.jobs.first), in: first)
        let media = first.root.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let copy = media.appendingPathComponent(item.id + ".mp4")
        try Data([1, 2, 3]).write(to: copy)
        // Simulate a process exit after installing the files and before retiring the job.
        try saved.write(to: index)
        let reopened = VideoLibraryStore(directory: first.root)
        XCTAssertEqual(reopened.movies.first?.id, item.id)
        let restored = account.queue()
        restored.connect(reopened)
        for _ in 0..<100 where !restored.jobs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(restored.jobs.isEmpty)
        XCTAssertTrue(restored.failures.isEmpty)
        let reads = await account.kv.readCount
        XCTAssertEqual(reads, 0, "The downloaded copy is already present.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))
        try FileManager.default.removeItem(at: copy)
        restored.enqueue(.download(item), in: reopened)
        for _ in 0..<100 where !restored.jobs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let after = await account.kv.readCount
        XCTAssertGreaterThan(after, 0, "A missing local copy must still request the bundle.")
    }

    @MainActor func testRefreshPersistsShowOnExistingCopyAndDiscardsOldAccountResponse() async throws {
        let account = Account(), first = try library(), queue = account.queue()
        var item = clip("4")
        let media = first.root.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let copy = media.appendingPathComponent(item.id + ".mp4")
        try Data([1]).write(to: copy)
        let library = VideoLibraryStore(directory: first.root)
        item.show = "New home"
        item.season = 2
        item.episode = 4
        _ = try await account.kv.put(key: item.key, contentType: "application/json", body: JSONEncoder().encode(item))
        await queue.refresh(library)
        XCTAssertNil(queue.listingError)
        XCTAssertEqual(library.movies.first?.episodeInfo, item.episodeInfo)
        XCTAssertEqual(VideoLibraryStore(directory: first.root).movies.first?.episodeInfo, item.episodeInfo)
        item.show = "Signed out"
        _ = try await account.kv.put(key: item.key, contentType: "application/json", body: JSONEncoder().encode(item))
        await account.kv.slowList()
        let request = Task { await queue.refresh(library) }
        for _ in 0..<100 where !queue.refreshing { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(queue.refreshing)
        account.current = HttpSyncConfig(baseURL: account.current.baseURL, token: "other-library", generation: 1)
        queue.connect(library)
        await request.value
        XCTAssertTrue(queue.remote.isEmpty)
        XCTAssertEqual(VideoLibraryStore(directory: first.root).movies.first?.show, "New home")
        XCTAssertEqual(try Data(contentsOf: copy), Data([1]))
        let downloads = await account.kv.downloadKeys
        XCTAssertTrue(downloads.isEmpty)
    }

    @MainActor func testAccountSwitchCancelsQueuedTransfersAndDoesNotImportTheOldQueue() throws {
        let account = Account(), library = try library()
        let queue = account.queue()
        queue.connect(library)
        queue.enqueue(.download(clip("1")), in: library)
        queue.enqueue(.download(clip("2")), in: library)
        account.current = HttpSyncConfig(baseURL: account.current.baseURL, token: "different", generation: 1)
        queue.enqueue(.download(clip("3")), in: library)
        XCTAssertEqual(queue.jobs.count, 2, "A stale row cannot start requests on the other account.")
        let restored = account.queue()
        restored.connect(library)
        XCTAssertTrue(restored.jobs.isEmpty)
        queue.connect(library)
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertTrue(library.movies.isEmpty)
    }
}


extension VideoPlaybackTests {
    func testDriveDownloadCanGrowButEvictionAndContentChangesStopPlayback() {
        typealias Signature = ExternalVideoAccess.Signature
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let partial = Signature(size: 8_192, modified: time, allocated: 4_096)
        let complete = Signature(size: 8_192, modified: time, allocated: 8_192)
        let unknown = Signature(size: 8_192, modified: time, allocated: nil)
        XCTAssertTrue(complete.allowsPlayback(after: complete))
        XCTAssertTrue(complete.allowsPlayback(after: partial))
        XCTAssertTrue(unknown.allowsPlayback(after: unknown))
        XCTAssertFalse(partial.allowsPlayback(after: complete))
        XCTAssertFalse(unknown.allowsPlayback(after: complete))
        XCTAssertFalse(Signature(size: 4_096, modified: time, allocated: 8_192).allowsPlayback(after: complete))
        XCTAssertFalse(Signature(size: 8_192, modified: time.addingTimeInterval(1), allocated: 8_192)
            .allowsPlayback(after: complete))
    }

    func testDrivePresenterRechecksMetadataOnEveryChange() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data(repeating: 37, count: 32_768).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let changes = DriveLossCounter()
        let access = try ExternalVideoAccess(url: file, movieID: ContentHash.movie(at: file)) { done in
            changes.record()
            done()
        }
        defer { access.close() }
        access.presentedItemDidChange()
        XCTAssertEqual(changes.count, 0, "An attribute-only notification must leave playback alone")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: file.path)
        access.presentedItemDidChange()
        XCTAssertGreaterThan(changes.count, 0, "A same-size rewrite must invalidate the read grant")
    }
}

private nonisolated final class DriveLossCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    var count: Int { lock.withLock { total } }
    func record() { lock.withLock { total += 1 } }
}


extension VideoPlaybackTests {
    @MainActor private final class EpisodeClock {
        var time = 10.0
        var date: Date { Date(timeIntervalSince1970: 1_720_000_000 + time) }
        func makeHistory(_ root: URL, defaults: UserDefaults) -> MediaEpisodeHistory {
            let history = MediaEpisodeHistory(defaults: defaults, wallClock: { self.date }, clock: { self.time })
            history.configure(root: root)
            return history
        }
    }

    func testEpisodeUpgradeKeepsLegacyRowsAndOnlyRemovesAbandonedExports() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("VideoActivity")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stale = folder.appendingPathComponent("Seiun-Video-\(UUID().uuidString).jsonl")
        let other = folder.appendingPathComponent("Seiun-Video-mine.jsonl")
        for url in [stale, other] {
            try Data("test".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: url.path)
        }
        let now = Calendar.current.startOfDay(for: .now)
        let legacy = MediaSessionSummary(id: "old", movieID: "legacy", title: "Episode 1", show: nil,
            season: nil, episode: nil, started: now, ended: now.addingTimeInterval(5),
            startPosition: 0, position: 5, duration: 120, metrics: .init(watched: 5),
            hours: [MediaPlaybackHour(start: now, seconds: 5)])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let summary = String(decoding: try encoder.encode(legacy), as: UTF8.self)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("episodes.sqlite").path, &handle), SQLITE_OK)
        let setup = """
            CREATE TABLE sessions (id TEXT PRIMARY KEY, movie TEXT NOT NULL, data BLOB NOT NULL);
            CREATE TABLE actions (data BLOB NOT NULL);
            INSERT INTO sessions VALUES('old', 'legacy', '\(summary)');
            INSERT INTO actions VALUES('{"sessionID":"old","kind":"start"}');
            """
        let created = sqlite3_exec(handle, setup, nil, nil, nil)
        sqlite3_close(handle)
        XCTAssertEqual(created, SQLITE_OK)
        let db = MediaEpisodeDatabase(root: root, kind: .video)
        let earlier = try await db.playbackSpans(on: now, calendar: .current)
        XCTAssertEqual(earlier.map(\.seconds), [5])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        let first = try await db.export()
        let reopened = MediaEpisodeDatabase(root: root, kind: .video)
        // The same session may generate multiple blocks when many lines overlap.
        let events = (0..<600).map { i in
            MediaEpisodeAction(sessionID: legacy.id, at: now, kind: .cue, position: 5, rate: 1,
                watched: 5, paused: 0, focused: 5, source: nil, value: Double(i), cueID: nil, cueStart: nil, cueEnd: nil)
        }
        reopened.enqueue(legacy, events: events)
        let second = try await reopened.export()
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path), "Another live share must survive reopening")
        let lines = try String(contentsOf: second, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 603)
        XCTAssertTrue(lines[0].contains(#""medium":"video""#))
        XCTAssertTrue(lines[2].contains(#""kind":"start""#))
        let values = try lines.dropFirst(3).map { line in
            let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return try XCTUnwrap((row?["data"] as? [String: Any])?["value"] as? Int)
        }
        XCTAssertEqual(values, Array(0..<600))
    }

    /// Exercise real SQLite checkpoint writes, close/reopen, then stream the export.
    /// Opt into a longer storage benchmark without slowing every release check.
    func testDamagedEpisodeRecordsDoNotHideIntactHistoryOrExport() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = MediaEpisodeDatabase(root: root, kind: .video)
        let timestamp = Date()
        let good = MediaSessionSummary(id: "good", movieID: "movie", title: "Entry", show: nil,
            season: nil, episode: nil, started: timestamp, ended: timestamp,
            startPosition: 0, position: 2, duration: 120)
        db.enqueue(good, events: [])
        _ = try await db.summaries()
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("VideoActivity/episodes.sqlite").path, &handle), SQLITE_OK)
        let status = sqlite3_exec(handle, """
            INSERT INTO sessions (id,movie,data) VALUES ('bad','movie','{');
            INSERT INTO actions(data,expandedBytes) VALUES (x'11223344',120);
            INSERT INTO actions(data,expandedBytes) VALUES ('{"sessionID":"good","kind":"start"}',NULL);
            """, nil, nil, nil)
        sqlite3_close(handle)
        XCTAssertEqual(status, SQLITE_OK)
        let report = try await db.summaryReport()
        XCTAssertEqual(report.skipped, 1)
        XCTAssertEqual(report.rows.count, 1)
        let sessions = try await db.sessions(for: "movie")
        XCTAssertEqual(sessions.map(\.id), ["good"])
        let exported = try await db.exportReport()
        XCTAssertEqual(exported.skipped, 2)
        let lines = try String(contentsOf: exported.url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        for line in lines { XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(line.utf8))) }
    }

    func testEpisodeJournalStorageAndLosslessExport() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let longRun = ProcessInfo.processInfo.environment["SEIUN_STATISTICS_STRESS"] == "1"
        let episodes = longRun ? 100 : 4
        let db = MediaEpisodeDatabase(root: root, kind: .video)
        let date = Date(timeIntervalSince1970: 1_720_000_000)
        let actions: [MediaEpisodeEvent] = [.cue, .input, .wordTap, .lookupResult, .pauseRequest,
                                             .translationView, .cardAttempt, .cardSent, .playRequest, .cue]
        for episode in 0..<episodes {
            let start = date.addingTimeInterval(Double(episode) * 1800)
            var summary = MediaSessionSummary(id: UUID().uuidString, movieID: "movie-\(episode)",
                title: "Test episode \(episode)", show: "Test series", season: 1, episode: episode,
                started: start, ended: start, startPosition: 0, position: 0, duration: 1500)
            for batch in 0..<100 {
                let position = Double(batch) * 13.351
                let cue = SubtitleCue(start: position, end: position + 4.84, text: "Fixture \(episode), \(batch)")
                var events: [MediaEpisodeAction] = []
                for (i, kind) in actions.enumerated() {
                    let t = Double(batch * 15) + Double(i) * 1.458349291
                    let line = i == 0 || i == 2 || i == 3 || i == 5 || i == 6 || i == 9
                    let value = kind == .wordTap ? Double(batch) : nil
                    summary.metrics.count(kind, source: nil, value: value)
                    events.append(MediaEpisodeAction(sessionID: summary.id, at: start.addingTimeInterval(t),
                        kind: kind, position: position + Double(i) * 1.025, rate: 1.25, watched: t * 0.6,
                        paused: t * 0.4, focused: t, source: i == 1 ? "touch" : nil, value: value,
                        cueID: line ? cue.id : nil, cueStart: line ? cue.start : nil, cueEnd: line ? cue.end : nil))
                }
                summary.position = position
                summary.ended = start.addingTimeInterval(Double(batch + 1) * 15)
                db.enqueue(summary, events: events)
            }
            // A queue barrier also bounds the test producer's memory.
            let soFar = try await db.sessions(for: summary.movieID)
            XCTAssertEqual(soFar.first?.metrics, summary.metrics)
        }
        let reopened = MediaEpisodeDatabase(root: root, kind: .video)
        let summaries = try await reopened.summaries()
        XCTAssertEqual(summaries.count, episodes)
        let url = try await reopened.export()
        let file = url.deletingLastPathComponent().appendingPathComponent("episodes.sqlite")
        let size = try XCTUnwrap(file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let reportedSize = try await reopened.storageBytes()
        XCTAssertEqual(reportedSize, Int64(size), "History Options must exclude the temporary export")
        let exportSize = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        print("Media storage: \(episodes * 1000) events, \(episodes) episodes, SQLite \(size) bytes, JSONL \(exportSize) bytes")
        XCTAssertLessThan(size * 2, exportSize, "The journal must stay compact for a tap-heavy history")
        let raw = try Data(contentsOf: url, options: .mappedIfSafe)
        XCTAssertEqual(raw.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }, 1 + episodes + episodes * 1000)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        struct Event: Decodable { let data: MediaEpisodeAction }
        var index = 0
        for line in raw.split(separator: 10).dropFirst(1 + episodes) {
            let item = try decoder.decode(Event.self, from: line).data
            guard actions[index % 10] == item.kind, item.position == Double((index / 10) % 100) * 13.351 + Double(index % 10) * 1.025
            else { return XCTFail("Event order or value changed at \(index)") }
            index += 1
        }
        XCTAssertEqual(index, episodes * 1000)
        let last = try XCTUnwrap(raw.dropLast().lastIndex(of: 10))
        let event = try decoder.decode(Event.self, from: raw[(last + 1)...]).data
        XCTAssertEqual(event.kind, .cue)
        XCTAssertEqual(event.cueStart, 99 * 13.351)
        let latest = try await reopened.sessions(for: "movie-\(episodes - 1)")
        XCTAssertEqual(event.sessionID, latest.first?.id)
    }

    @MainActor func testEpisodeActivitySurvivesReactivationRecoveryAndStudyingTheLastLine() async throws {
        let (player, movie, _) = try await playing(seconds: 15, source: Self.localMovie)
        let history = player.videoStudy.episodes
        let initial = try XCTUnwrap(player.player.drawable as? UIView)
        player.toggle()
        try await Self.wait(6, "first pause") { player.player.state == .paused }
        player.setVideoStudyActive(false)
        player.recordVideoEvent(.wordTap)
        player.setVideoStudyActive(true)
        player.recordVideoEvent(.wordTap) // No poll between activation and tap.
        player.suspendForBackground()
        player.restoreAfterBackground()
        let preview = try replaceSurface(initial, for: player)
        try await Self.wait(12, "paused preview") { player.player.state == .paused && player.hasVideo }
        player.play()
        XCTAssertTrue((player.player.drawable as? UIView) === preview)
        try await Self.wait(12, "decoder recovery") { player.isPlaying && player.time > 0.5 }
        let recovered = try await history.sessions(for: movie.id)
        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered.first?.metrics.wordTaps, 1)
        XCTAssertEqual(recovered.first?.metrics.pauses, 1)
        XCTAssertGreaterThan(player.duration, 3)
        player.seek(player.duration - 2.5)
        try await Self.wait(12, "last frame") { !player.intendsToPlay }
        let ended = try await history.summaries()
        let first = try XCTUnwrap(ended.first?.firstCompletionElapsed)
        player.recordVideoEvent(.wordTap)
        player.recordVideoEvent(.translationView, source: "archive")
        player.recordVideoEvent(.translationView, source: "opening")
        player.recordVideoEvent(.translationView, source: "opening")
        XCTAssertEqual(player.videoStudy.lifetime.translations, 3)
        XCTAssertEqual(player.videoStudy.lifetime.lookups, 2)
        player.close()
        let totals = try await history.summaries()
        XCTAssertEqual(totals.first?.firstCompletionElapsed, first)
        XCTAssertEqual(totals.first?.metrics.completions, 1)
        XCTAssertEqual(totals.first?.metrics.wordTaps, 2)
        XCTAssertEqual(totals.first?.metrics.translations, 3)
    }

    @MainActor func testMediaPausedFocusEarnsOnlyItsActualSecondsAcrossMidnight() {
        let midnight = Calendar.current.startOfDay(for: .now)
        var date = midnight.addingTimeInterval(-10)
        let study = MediaStudy(kind: .podcast, wallClock: { date })
        study.sample(playing: false, cues: [], time: 4, now: 0)
        date = midnight.addingTimeInterval(120)
        study.finish(now: 130)
        XCTAssertEqual(study.lifetime.studied, 15)
        XCTAssertEqual(study.lifetime.watched, 0)
        XCTAssertEqual(study.dailyCounts[midnight]?.studied, 5)
        let yesterday = Calendar.current.startOfDay(for: midnight.addingTimeInterval(-1))
        XCTAssertEqual(study.dailyCounts[yesterday]?.studied, 10)
    }

    @MainActor func testMediaWaitingIsNotFocusedAndTrendsDoNotOverflow() {
        let study = MediaStudy(kind: .podcast)
        study.sample(playing: true, cues: [], time: 1, now: 4)
        study.sample(playing: false, cues: [], time: 1, waiting: true, now: 5)
        study.sample(playing: true, cues: [], time: 2, now: 60)
        study.finish(now: 61)
        XCTAssertEqual(study.lifetime.watched, 2)
        XCTAssertEqual(study.lifetime.studied, 2)
        var total = MediaStudyCounts()
        for _ in 0..<90 { total.add(MediaStudyCounts(lookups: Int.max / 64)) }
        XCTAssertEqual(total.lookups, Int.max)
    }

    @MainActor func testMediaTimelineSplitsMidnightAndKeepsPodcastAndVideoHistoriesIndependent() async throws {
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let day = Calendar.current.startOfDay(for: .now)
        var elapsed = 0.0
        func history(_ kind: MediaStudyKind) -> MediaEpisodeHistory {
            let log = MediaEpisodeHistory(kind: kind, defaults: defaults,
                wallClock: { day.addingTimeInterval(elapsed - 0.5) }, clock: { elapsed })
            log.configure(root: directory)
            return log
        }
        let video = history(.video), podcast = history(.podcast)
        for log in [video, podcast] {
            log.sample(id: "same", title: "Episode 1", position: 0, duration: 200, rate: 2, phase: .playing)
        }
        elapsed = 1
        video.sample(id: "same", title: "Episode 1", position: 2, duration: 200, rate: 2, phase: .paused)
        podcast.finish()
        elapsed = 180
        video.suspend("inactive")
        elapsed += 3600
        video.sample(id: "same", title: "Episode 1", position: 180, duration: 200, rate: 1, phase: .playing)
        elapsed += 1
        video.finish()
        let today = try await video.playbackSpans(on: day)
        let yesterday = try await video.playbackSpans(on: day.addingTimeInterval(-10))
        XCTAssertEqual(today.map(\.seconds), [0.5, 1])
        XCTAssertEqual(yesterday.map(\.seconds), [0.5])
        XCTAssertEqual(today.map(\.title), ["Episode 1", "Episode 1"])
        video.enabled = false
        XCTAssertFalse(history(.video).enabled)
        XCTAssertTrue(history(.podcast).enabled)
        try await video.clear()
        let empty = try await video.playbackSpans(on: day)
        let preserved = try await podcast.playbackSpans(on: day)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(preserved.map(\.seconds), [0.5])
    }

    @MainActor func testEpisodeTimeCountsLongPausesExcludesInactiveAndFreezesFirstFinish() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = EpisodeClock()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = clock.makeHistory(root, defaults: defaults)
        let movie = LocalMovie(id: "a", title: "A", bookmark: Data(), addedAt: clock.date)
        func sample(_ phase: MediaEpisodeHistory.Phase, _ position: Double) {
            history.sample(movie: movie, position: position, duration: 1200, rate: 2, phase: phase)
        }
        sample(.waiting, 0)
        clock.time += 100
        sample(.playing, 0)
        clock.time += 1
        sample(.playing, 2)
        clock.time += 1
        history.record(.pauseRequest, position: 4)
        sample(.paused, 4)
        clock.time += 45
        history.record(.translationResult, source: "saved", value: 36)
        history.record(.pronunciation, source: "automatic")
        clock.time += 15
        history.record(.wordTap)
        history.record(.lookupResult, value: 1)
        history.record(.translationView)
        clock.time += 10
        history.suspend("statistics")
        clock.time += 300
        history.suspend("inactive")
        history.record(.input)
        sample(.paused, 4)
        clock.time += 5
        history.record(.seek, position: 4, value: 1150)
        sample(.waiting, 1150)
        clock.time += 10
        sample(.playing, 1150)
        clock.time += 0.5
        history.finish(position: 1151)
        clock.time += 86400
        sample(.playing, 1151)
        clock.time += 1
        history.finish(.completed, position: 1200)
        // A second end notification may be delivered during teardown.
        history.finish(.completed)
        sample(.playing, 0)
        clock.time += 1
        history.finish(position: 2)
        let rows = try await history.summaries()
        let episode = try XCTUnwrap(rows.first)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(episode.sessionCount, 3)
        XCTAssertEqual(episode.metrics.watched, 4.5, accuracy: 0.001)
        XCTAssertEqual(episode.metrics.paused, 75, accuracy: 0.001)
        XCTAssertEqual(episode.metrics.elapsed, 79.5, accuracy: 0.001)
        XCTAssertEqual(episode.metrics.focused, 34.5, accuracy: 0.001)
        XCTAssertEqual(episode.firstCompletionElapsed, 78.5)
        XCTAssertEqual(episode.metrics.pauses, 1)
        XCTAssertEqual(episode.metrics.completions, 1)
        XCTAssertEqual(episode.metrics.wordTaps, 1)
        XCTAssertEqual(episode.metrics.lookups, 1)
        XCTAssertEqual(episode.metrics.translations, 1)
        XCTAssertEqual(episode.metrics.inputs, 0)
        XCTAssertEqual(episode.metrics.seeks, 1)
        let loaded = clock.makeHistory(root, defaults: defaults)
        let sessions = try await loaded.sessions(for: "a")
        XCTAssertEqual(sessions.map(\.position), [2, 1200, 1151])
        XCTAssertEqual(sessions.map(\.startPosition), [0, 1151, 0])
        let restored = try await loaded.summaries()
        XCTAssertEqual(restored.first?.metrics, episode.metrics)
        XCTAssertEqual(restored.first?.firstCompletionElapsed, 78.5)
    }

    @MainActor func testEpisodeJournalPersistsEveryInteractionWithoutTextOrDuplicateCheckpoints() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = EpisodeClock()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = clock.makeHistory(root, defaults: defaults)
        let a = LocalMovie(id: "first", title: "Same\nTitle", bookmark: Data("secret bookmark".utf8),
                           localVideoFile: "private/video.mov", addedAt: clock.date, show: "Harbour", season: 1, episode: 1)
        var b = LocalMovie(id: "second", title: a.title, bookmark: Data(), addedAt: clock.date)
        b.episode = 2
        let cue = SubtitleCue(start: 1, end: 3, text: "Never export the line")
        for _ in 0..<3 {
            history.sample(movie: a, position: 2, duration: 30, rate: 1, phase: .playing, cues: [cue], subtitleTime: 2)
            clock.time += 0.1
        }
        history.resetCues()
        history.sample(movie: a, position: 2, duration: 30, rate: 1, phase: .playing, cues: [cue], subtitleTime: 2)
        for i in 0..<180 {
            history.record(.input, source: "touch")
            history.record(.wordTap, cue: cue, value: Double(i))
            history.record(.lookupResult, cue: cue, value: i % 2 == 0 ? 1 : 0)
            history.record(.translationView, cue: cue, source: "history")
        }
        history.record(.translationReplay, cue: cue)
        history.record(.subtitleJump, cue: cue, source: "keyboardPrevious")
        history.record(.translationRequest, source: "batch")
        history.record(.translationSaved, source: "batch", value: 12)
        history.record(.translationResult, source: "cancelled")
        history.record(.translationRequest, cue: cue, source: "line")
        history.record(.translationSaved, cue: cue, source: "line", value: 1)
        history.record(.translationResult, cue: cue, source: "line", value: 1)
        history.record(.frameTranslation, source: "whole")
        history.record(.cardAttempt)
        history.suspend("inactive")
        history.record(.cardSent, source: "mobile")
        let live = try await history.summaries()
        XCTAssertEqual(live.first?.metrics.cues, 2)
        XCTAssertEqual(live.first?.metrics.inputs, 180)
        XCTAssertEqual(live.first?.metrics.wordTaps, 180)
        XCTAssertEqual(live.first?.metrics.lookups, 90)
        XCTAssertEqual(live.first?.metrics.replays, 2)
        XCTAssertEqual(live.first?.metrics.cards, 1)
        XCTAssertEqual(live.first?.metrics.translations, 180)
        XCTAssertEqual(live.first?.metrics.translationRequests, 2)
        XCTAssertEqual(live.first?.metrics.linesSaved, 13)
        XCTAssertEqual(live.first?.metrics.frameRequests, 1)
        clock.time += 10
        history.sample(movie: b, position: 7, duration: 22, rate: 1, phase: .paused)
        clock.time += 3
        history.finish()
        let episodes = try await history.summaries()
        XCTAssertEqual(episodes.map(\.id), ["second", "first"])
        XCTAssertEqual(episodes.first?.metrics.wordTaps, 0)
        XCTAssertEqual(episodes.first?.metrics.paused, 3)
        let file = try await history.export()
        defer { try? FileManager.default.removeItem(at: file) }
        let contents = try String(contentsOf: file, encoding: .utf8)
        for text in [cue.text, "secret bookmark", "private/video.mov"] { XCTAssertFalse(contents.contains(text)) }
        let rows = try contents.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        XCTAssertEqual(rows.first?["version"] as? Int, 1)
        XCTAssertEqual(rows.filter { $0["type"] as? String == "session" }.count, 2)
        let events = rows.filter { $0["type"] as? String == "event" }.compactMap { $0["data"] as? [String: Any] }
        let taps = events.filter { $0["kind"] as? String == "wordTap" }
        XCTAssertEqual(taps.compactMap { $0["value"] as? Int }, Array(0..<180))
        XCTAssertEqual(taps.first?["cueID"] as? String, cue.id)
        XCTAssertEqual(taps.first?["position"] as? Double, 2)
        XCTAssertEqual(events.filter { $0["kind"] as? String == "start" }.count, 2)
    }

    @MainActor func testEpisodeClearAndOptOutNeverRewriteLegacyVideoStatistics() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("VideoStudy.json")
        let original = Data("preserve these bytes".utf8)
        try original.write(to: legacy)
        let activity = root.appendingPathComponent("VideoActivity", isDirectory: true)
        try FileManager.default.createDirectory(at: activity, withIntermediateDirectories: true)
        let clock = EpisodeClock()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = clock.makeHistory(root, defaults: defaults)
        let movie = LocalMovie(id: "a", title: "Film", bookmark: Data(), addedAt: clock.date)
        func sample() { history.sample(movie: movie, position: 4, duration: 30, rate: 1, phase: .paused) }
        sample()
        clock.time += 5
        history.enabled = false
        clock.time += 90
        sample()
        history.record(.wordTap)
        let stored = try await history.summaries()
        XCTAssertEqual(stored.first?.metrics.elapsed, 5)
        XCTAssertEqual(stored.first?.metrics.wordTaps, 0)
        XCTAssertFalse(clock.makeHistory(root, defaults: defaults).enabled)
        history.enabled = true
        sample()
        for _ in 0..<100 { history.record(.wordTap) }
        let file = try await history.export()
        XCTAssertEqual(try activity.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try await history.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        history.finish()
        let empty = try await history.summaries()
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(try Data(contentsOf: legacy), original)
        sample()
        history.record(.wordTap)
        history.finish()
        let fresh = try await history.summaries()
        XCTAssertEqual(fresh.first?.metrics.wordTaps, 1)
        XCTAssertEqual(fresh.first?.sessionCount, 1)
    }
}

extension VideoPlaybackTests {
    @MainActor func testVideoStudyCountsOnlyActivePlaybackAndPausedStudy() throws {
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("VideoStudy.json")
        let study = MediaStudy()
        study.load(from: file)
        let cue = SubtitleCue(start: 0, end: 1, text: "世界")
        study.sample(playing: true, cues: [cue], time: 0, now: 100)
        study.sample(playing: true, cues: [cue], time: 0.5, now: 100.5)
        study.sample(playing: false, cues: [cue], time: 0.6, now: 101)
        study.sample(playing: false, cues: [], time: 0.6, now: 141)
        XCTAssertEqual(study.lifetime, MediaStudyCounts(watched: 1, studied: 16, cues: 1))
        study.activity(lookup: true, now: 142)
        study.activity(translation: true, now: 143)
        study.sample(playing: false, cues: [], time: 0.6, now: 144)
        XCTAssertEqual(study.lifetime.studied, 18)
        study.sample(playing: true, cues: [cue], time: 0.6, now: 145)
        XCTAssertEqual(study.lifetime.cues, 1, "Resuming a paused cue is not a replay")
        study.sample(playing: true, cues: [cue], time: 1.2, now: 146)
        XCTAssertEqual(study.lifetime.cues, 1, "Lingering text must not count")
        study.resetPass()
        study.sample(playing: true, cues: [cue], time: 0.1, now: 147)
        study.finish(now: 148)
        let expected = MediaStudyCounts(watched: 4, studied: 22, cues: 2, lookups: 1, translations: 1)
        XCTAssertEqual(study.lifetime, expected)
        let restored = MediaStudy()
        restored.load(from: file)
        XCTAssertNil(restored.warning)
        XCTAssertEqual(restored.lifetime, expected)
        XCTAssertEqual(restored.recent(days: 7), expected)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(cue.text))
    }

    @MainActor func testVideoStudyBackgroundBoundariesAndOverlappingCues() {
        let study = MediaStudy()
        let a = SubtitleCue(start: 0, end: 3, text: "一")
        let b = SubtitleCue(start: 1, end: 2, text: "二")
        study.sample(playing: true, cues: [a], time: 0, now: 0)
        study.sample(playing: true, cues: [a, b], time: 1, now: 1)
        study.finish(reset: false, now: 1.5)
        study.sample(playing: true, cues: [a, b], time: 1.5, now: 5000)
        study.sample(playing: true, cues: [a, b], time: 2.2, now: 5001)
        XCTAssertEqual(study.lifetime, MediaStudyCounts(watched: 2.5, studied: 2.5, cues: 2))
        study.resetPass()
        study.sample(playing: true, cues: [a], time: 0.1, now: 5001)
        XCTAssertEqual(study.lifetime.cues, 3)
    }

    @MainActor func testVideoStudyPreservesDamagedFile() throws {
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("VideoStudy.json")
        let original = Data("incomplete".utf8)
        try original.write(to: file)
        let study = MediaStudy()
        study.load(from: file)
        XCTAssertNotNil(study.warning)
        study.activity(lookup: true)
        study.finish()
        XCTAssertEqual(try Data(contentsOf: file), original)
    }
}

extension VideoPlaybackTests {
    @MainActor func testImportedTranslationHistorySearchJumpAndFullExport() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VideoLibraryStore(directory: root.appendingPathComponent("Library"))
        let translations = """
        1
        00:00:00,200 --> 00:00:02,800
        I like cats.

        2
        00:00:03,400 --> 00:00:05,600
        Off to school.
        """
        for episode in 1...2 {
            let files = ["mp4", "ja.srt", "translated.srt"].map {
                root.appendingPathComponent("Episode \(episode)." + $0)
            }
            try await VideoTestClip.write(to: files[0], seconds: 5 + episode, framesPerSecond: 6)
            try Self.subtitles.write(to: files[1], atomically: true, encoding: .utf8)
            try translations.write(to: files[2], atomically: true, encoding: .utf8)
            await library.importURLs(files)
            XCTAssertNil(library.error)
        }
        let movie = try XCTUnwrap(library.movies.first)
        let single = try await VideoTranslationArchive.load(library: library, movieID: movie.id)
        XCTAssertEqual(single.unavailable, 0)
        XCTAssertEqual(single.rows.map(\.movieID), [movie.id, movie.id])
        let english = try await single.matching(" SCHOOL  ")
        XCTAssertEqual(english.map(\.start), [3.4])
        let japanese = try await single.matching("学校")
        XCTAssertEqual(japanese.map(\.id), english.map(\.id))
        let all = try await VideoTranslationArchive.load(library: library, movieID: nil)
        XCTAssertEqual(Set(all.rows.map(\.id)).count, 4)
        let filtered = try await all.matching("猫")
        XCTAssertEqual(filtered.count, 2)
        let exported = try JSONDecoder().decode([VideoTranslationArchive.Row].self, from: all.json())
        XCTAssertEqual(exported.map(\.id), all.rows.map(\.id))
        XCTAssertEqual(exported.map(\.translation), ["I like cats.", "Off to school.", "I like cats.", "Off to school."])
        let track = try XCTUnwrap(library.track(for: movie))
        let partial = try await VideoTranslationArchive.entries(movie: movie, track: track,
            translations: [track.cues[1].id: "Only the second line", "stale": "Ignore this"])
        XCTAssertEqual(partial.map(\.cueID), [track.cues[1].id])
        let template = Data(PretranslatedSRT.render(source: track).utf8)
        let parsed = try PretranslatedSRT.parse(template, source: track, exported: true)
        XCTAssertEqual(parsed.map { $0.cue.id }, track.cues.map(\.id))
    }
}

extension VideoPlaybackTests {
    @MainActor func testRecentSubtitlesMenuRequiresReadyHistoryAndRetainsCompletedCues() throws {
        let track = try SubtitleTrack(data: Data("1\n00:00:00,317 --> 00:00:00,634\n前".utf8), filename: "Menu.srt")
        let player = VideoPlaybackController()
        player.keepLastSubtitle = false
        player.track = track
        defer { player.track = nil }
        XCTAssertFalse(player.canBrowseRecentSubtitles(loadedTrack: track.fingerprint))
        player.delay = -0.317
        XCTAssertEqual(player.displayedCues.map(\.text), ["前"])
        XCTAssertFalse(player.canBrowseRecentSubtitles(loadedTrack: nil))
        XCTAssertFalse(player.canBrowseRecentSubtitles(loadedTrack: "stale"))
        XCTAssertTrue(player.canBrowseRecentSubtitles(loadedTrack: track.fingerprint))
        player.delay = -0.7
        XCTAssertTrue(player.displayedCues.isEmpty)
        XCTAssertTrue(player.canBrowseRecentSubtitles(loadedTrack: track.fingerprint))
        player.delay = 0
        XCTAssertFalse(player.canBrowseRecentSubtitles(loadedTrack: track.fingerprint))
    }

    @MainActor func testTranslationHistoryOpensOnExactDelayedCueTransition() throws {
        let text = "1\n00:00:00,317 --> 00:00:00,634\n前\n\n2\n00:00:00,634 --> 00:00:00,951\n次"
        let track = try SubtitleTrack(data: Data(text.utf8), filename: "Timing.srt")
        let visible = track.active(at: 1.134, delay: 0.5)
        let page = try XCTUnwrap(VideoTranslationPage(movieID: "movie", track: track, visible: visible,
                                                       translations: [:], pausedAt: 1.134, delay: 0.5))
        XCTAssertEqual(page.opened.map(\.cue.text), ["次"])
        XCTAssertEqual(page.recent.map(\.cue.text), ["前", "次"])
    }

    @MainActor func testTranslationBrowserLimitsHistoryTo36AndKeepsActiveOverlaps() throws {
        let srt = (0..<44).map { i in
            String(format: "%d\n00:00:%02d,000 --> 00:00:%02d,000\n日本語%d\n", i + 1, i, i + 2, i)
        }.joined(separator: "\n")
        let track = try SubtitleTrack(data: Data(srt.utf8), filename: "history.srt")
        XCTAssertEqual(track.cues.count, 44)
        let active = track.active(at: 40.5)
        XCTAssertEqual(active.count, 2)
        let page = try XCTUnwrap(VideoTranslationPage(movieID: "movie", track: track, visible: active,
            translations: [active[0].id: "Earlier speaker"], pausedAt: 40.5))
        XCTAssertEqual(page.opened.map(\.cue), active)
        XCTAssertEqual(page.opened.first?.markdown, "Earlier speaker")
        XCTAssertNil(page.opened.last?.markdown)
        XCTAssertEqual(page.recent.map(\.cue), Array(track.cues[5...40]))
        XCTAssertEqual(page.openingIndex, 35)
        XCTAssertEqual(page.currentLine(at: page.openingIndex).cue, active.last)
        XCTAssertEqual(page.stepped(from: 35, by: 1), 35)
        XCTAssertEqual(page.stepped(from: 35, by: -1), 34)
        XCTAssertEqual(page.stepped(from: 0, by: -1), 0)
        XCTAssertEqual(page.stepped(from: 0, by: 1), 1)
        XCTAssertNil(VideoTranslationPage(movieID: "movie", track: track, visible: [], translations: [:], pausedAt: 0))
    }

    @MainActor func testTranslationBrowserKeepsCompletedDialogueUnderALingeringSign() throws {
        let srt = """
        1
        00:00:00,000 --> 00:00:20,000
        東京駅

        2
        00:00:05,000 --> 00:00:07,000
        行こう。

        3
        00:00:09,000 --> 00:00:11,000
        待って。

        4
        00:00:23,000 --> 00:00:24,000
        着いた。
        """
        let track = try SubtitleTrack(data: Data(srt.utf8), filename: "sign.srt")
        let sign = track.cues[0], spoken = track.cues[2]
        // Positive and negative delays straddle the next start or the last spoken
        // line on the raw clock. Keep the same rows as the displayed video.
        let cases: [(Double, Double)] = [(12, 0), (12, -4), (21, 3)]
        for (time, delay) in cases {
            let paused = time + delay
            let visible = track.active(at: paused, delay: delay, keepLast: true)
            XCTAssertEqual(visible, [sign])
            let page = try XCTUnwrap(VideoTranslationPage(movieID: "movie", track: track, visible: visible,
                translations: [sign.id: "Tokyo Station", spoken.id: "Wait."], pausedAt: paused, delay: delay))
            XCTAssertEqual(page.recent.map(\.cue), Array(track.cues.prefix(3)))
            XCTAssertEqual(page.opened.map(\.cue), [sign])
            XCTAssertEqual(page.currentLine(at: page.openingIndex).cue, sign, "Return must replay the visible sign")
            XCTAssertEqual(page.stepped(from: page.openingIndex, by: 1), page.openingIndex)
            let up = page.stepped(from: page.openingIndex, by: -1)
            XCTAssertEqual(page.currentLine(at: up).cue, spoken)
            XCTAssertEqual(page.currentLine(at: up).markdown, "Wait.")
            XCTAssertEqual(page.videoTime(for: spoken), spoken.start + delay)
            XCTAssertEqual(page.videoTime(for: sign), max(0, delay))
            XCTAssertEqual(page.stepped(from: up, by: 1), page.openingIndex)
            XCTAssertEqual(page.currentLine(at: page.stepped(from: up, by: -1)).cue, track.cues[1])
        }
    }

    @MainActor func testTranslationBrowserReplaysVisibleLineOlderThanHistoryWindow() throws {
        let sign = "1\n00:00:00,000 --> 00:00:59,000\n駅\n\n"
        let dialogue = (1...44).map { i in
            String(format: "%d\n00:00:%02d,000 --> 00:00:%02d,000\n台詞%d\n", i + 1, i, i + 1, i)
        }.joined(separator: "\n")
        let track = try SubtitleTrack(data: Data((sign + dialogue).utf8), filename: "long-sign.srt")
        let visible = track.active(at: 47)
        let page = try XCTUnwrap(VideoTranslationPage(movieID: "movie", track: track, visible: visible,
            translations: [:], pausedAt: 47))
        XCTAssertEqual(page.recent.map(\.cue), Array(track.cues.suffix(36)))
        XCTAssertEqual(page.currentLine(at: page.openingIndex).cue, track.cues.first)
        let latest = page.stepped(from: page.openingIndex, by: -1)
        XCTAssertEqual(page.currentLine(at: latest).cue, track.cues.last)
        XCTAssertEqual(page.stepped(from: latest, by: 1), page.openingIndex)
    }

    @MainActor func testTranslationDismissalFollowsCaptionBottomAndStaysClearOfCard() throws {
        let text = "1\n00:00:00,000 --> 00:00:01,000\n次"
        let track = try SubtitleTrack(data: Data(text.utf8), filename: "close.srt")
        let page = try XCTUnwrap(VideoTranslationPage(movieID: "movie", track: track, visible: track.cues,
            translations: [:], pausedAt: 0.5, buttonOffset: 210))
        for screen in [CGSize(width: 744, height: 1040), CGSize(width: 1100, height: 744),
                       CGSize(width: 390, height: 800), CGSize(width: 790, height: 315)] {
            for reserved in [CGFloat(0), 100, 160] {
                let caption = CGRect(x: 10, y: screen.height - reserved - 80, width: screen.width - 20, height: 80)
                let close = try XCTUnwrap(page.closeButton(in: caption))
                XCTAssertEqual(close.maxY, caption.maxY)
                XCTAssertEqual(close.midX, min(caption.midX + 210, caption.maxX - 22))
                XCTAssertEqual(close.size, CGSize(width: 44, height: 44))
                for style in [PopupCardStyle(), PopupCardStyle(width: 900, height: 1100)] {
                    let card = VideoTranslationPage.cardFrame(available: screen, style: style, avoiding: close)
                    XCTAssertTrue(CGRect(origin: .zero, size: screen).contains(card))
                    XCTAssertTrue(card.maxY <= close.minY - 8 || card.minY >= close.maxY + 8 ||
                                  card.maxX <= close.minX - 8)
                    XCTAssertGreaterThanOrEqual(card.height, 240)
                    if screen.height >= 700 {
                        XCTAssertEqual(card.width, VideoTranslationPage.cardSize(available: screen, style: style).width)
                    }
                }
            }
        }
    }

    @MainActor func testTranslationCardFitsBesideRaisedSubtitleInShortWindow() {
        let screen = CGSize(width: 560, height: 380)
        let button = CGRect(x: 310, y: 165, width: 44, height: 44)
        let card = VideoTranslationPage.cardFrame(available: screen, style: .init(), avoiding: button)
        XCTAssertLessThanOrEqual(card.maxX, button.minX - 8)
        XCTAssertGreaterThanOrEqual(card.height, 340)
    }

    @MainActor func testTranslationCardPreservesCenteredSizeWhenAlreadyClearOrOpenedByKeyboard() {
        let screen = CGSize(width: 1024, height: 768)
        let style = PopupCardStyle(width: 800, height: 540)
        let button = CGRect(x: 650, y: 700, width: 44, height: 44)
        for target in [button, nil] {
            XCTAssertEqual(VideoTranslationPage.cardFrame(available: screen, style: style, avoiding: target),
                           CGRect(x: 112, y: 114, width: 800, height: 540))
        }
    }

    @MainActor func testTranslationCardUsesTabletWidthAndStaysInsidePhone() {
        for screen in [CGSize(width: 744, height: 1040), CGSize(width: 1366, height: 960),
                       CGSize(width: 390, height: 800), CGSize(width: 790, height: 315)] {
            let card = VideoTranslationPage.cardSize(available: screen, style: .init())
            XCTAssertGreaterThanOrEqual(card.width, screen.width * 0.92)
            XCTAssertLessThanOrEqual(card.width, screen.width)
            XCTAssertGreaterThanOrEqual(card.height, screen.height * 0.90)
            XCTAssertLessThanOrEqual(card.height, screen.height)
            let picture = PictureLayout.fit(frame: CGSize(width: 480, height: 960), crop: .full, zoom: 1, in: screen)
            let caption = picture.subtitleBounds(in: screen, includeBottomMargin: true, minimumWidth: screen.width)
            XCTAssertEqual(caption.width, screen.width, accuracy: 0.5)
            XCTAssertEqual(caption.maxY, screen.height, accuracy: 0.5)
        }
        let custom = VideoTranslationPage.cardSize(available: CGSize(width: 1024, height: 768),
                                                   style: .init(width: 800, height: 540))
        XCTAssertEqual(custom, CGSize(width: 800, height: 540))
    }
}


extension VideoPlaybackTests {
    @MainActor func testVideoAnkiUsesReadingsTranslationAndLapisFieldsWithoutRewritingCustomTemplates() {
        let video = VideoAnkiFields(sentence: "猫<&猫", tokens: [RubyToken(surface: "猫", reading: "ねこ", offset: 0)],
                                    translation: "**Cat** & dog\n<script>bad()</script>", picture: nil)
        XCTAssertEqual(MiningContext.highlighted("猫", in: video.sentence), "<b>猫</b>&lt;&amp;<b>猫</b>")
        XCTAssertTrue(video.readings.contains("<rt>ねこ</rt>"))
        XCTAssertFalse(video.readings.contains("data-char"))
        XCTAssertTrue(video.translation.contains("Cat"))
        XCTAssertFalse(video.translation.contains("<script>"))
        let original = AnkiNoteType(name: "Lapis", fields: ["Expression", "Sentence", "SentenceFurigana", "Glossary", "Picture"])
        let expanded = AnkiNoteType(name: "Mining ig · Lapis", fields: original.fields + ["SentenceTranslation"])
        let defaults = AnkiFieldMapper.automaticMappings(expanded.name, fields: expanded.fields)
        let fields = video.mappings(defaults, model: expanded)
        XCTAssertEqual(fields["SentenceFurigana"], "{sentence-furigana}")
        XCTAssertEqual(fields["SentenceTranslation"], "{sentence-translation}")
        XCTAssertEqual(fields["Picture"], "{book-cover}")
        XCTAssertEqual(fields["Glossary"], "{glossary}")
        XCTAssertNil(defaults["SentenceTranslation"])
        XCTAssertTrue(video.mappings(defaults, model: original)["Glossary"]?.contains("{sentence-translation}") == true)
        var withFrame = defaults
        withFrame["Picture"] = "{video-screenshot}"
        for model in [original, expanded] {
            var expected = video.mappings(defaults, model: model)
            expected["Picture"] = "{video-screenshot}"
            XCTAssertEqual(video.mappings(withFrame, model: model), expected)
        }
        withFrame["SentenceFurigana"] = "{reading}"
        XCTAssertEqual(video.mappings(withFrame, model: expanded), withFrame)
        let untranslated = VideoAnkiFields(sentence: "猫", tokens: [], translation: nil, picture: nil)
        XCTAssertEqual(untranslated.mappings(defaults, model: original)["Glossary"], "{glossary}")
        XCTAssertNil(untranslated.mappings(defaults, model: expanded)["SentenceTranslation"])
        var custom = defaults
        custom["SentenceFurigana"] = "{reading}"
        custom["SentenceTranslation"] = ""
        custom["Picture"] = nil
        XCTAssertEqual(video.mappings(custom, model: expanded), custom)
    }

    @MainActor func testReportScreenshotIncludesPausedVideoAndOverlayWithoutChangingPlayback() async throws {
        let window = try XCTUnwrap(UIApplication.activeKeyWindow)
        let host = UIView(frame: CGRect(x: 4, y: 8, width: 320, height: 180))
        window.addSubview(host)
        defer { host.removeFromSuperview() }
        // The fixture decodes an actual H.264 grey ramp. A black layer simulates
        // hardware output omitted by UIKit even on simulators that can draw it.
        let (playback, _, _) = try await playing(seconds: 12, host: host)
        playback.pause()
        try await Self.wait(12, "paused picture") {
            playback.player.state == .paused && playback.hasVideo && !playback.isPlaying
        }
        let player = playback.player, session = playback.playbackSessionID, before = playback.time
        let surface = try XCTUnwrap(player.drawable as? VLCVideoContainer)
        let blank = UIView(frame: surface.bounds)
        blank.backgroundColor = .black
        surface.addSubview(blank)
        let caption = UIView(frame: CGRect(x: 184, y: 68, width: 34, height: 44))
        caption.backgroundColor = .white
        host.addSubview(caption)
        playback.setCrop(PictureCrop(x: 0.10, y: 0, width: 0.75, height: 1))
        playback.setZoom(1.5)
        surface.setRendererScale(CGSize(width: 1.5, height: 1))
        let layerCount = surface.layer.sublayers?.count
        let source = BugReportSource(host, playback: playback)
        let bytes = await source.capture()
        let preview = try BugReportImage.sanitized(XCTUnwrap(bytes))
        let pixels = try XCTUnwrap(CGContext(data: nil, width: 32, height: 18, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        pixels.draw(preview.pixels, in: CGRect(x: 0, y: 0, width: 32, height: 18))
        let row = try XCTUnwrap(pixels.data).assumingMemoryBound(to: UInt8.self).advanced(by: 9 * 32)
        XCTAssertLessThan(row[5], 25, "Do not show pixels hidden by crop or zoom")
        XCTAssertGreaterThan(row[10], 55, "Include the paused picture")
        XCTAssertGreaterThan(row[19], 225, "Keep the caption above the picture")
        XCTAssertLessThan(row[25], 25)
        XCTAssertEqual(surface.layer.sublayers?.count, layerCount)
        XCTAssertTrue(playback.player === player && player.drawable as? UIView === surface)
        XCTAssertEqual(playback.playbackSessionID, session)
        XCTAssertFalse(playback.isOpening || playback.intendsToPlay)
        XCTAssertEqual(playback.time, before, accuracy: 0.05)
        playback.play()
        let moving = await source.capture()
        XCTAssertNil(moving, "Never silently capture a different frame")
        try await Self.wait(8, "same movie resumes") { playback.isPlaying && playback.time > before + 0.5 }
        XCTAssertTrue(playback.player === player)
    }

    @MainActor func testVideoAnkiCapturesOnlyThePausedCueAndDoesNotMovePlayer() async throws {
        let realClip = Self.localMovie
        let (playback, movie, library) = try await playing(seconds: 9, source: realClip)
        playback.pause()
        try await Self.wait(12, "paused test clip") { playback.player.state == .paused && playback.hasVideo }
        let file = library.root.appendingPathComponent("Test.srt")
        try "1\n00:00:00,000 --> 00:00:08,900\n猫です。\n".write(to: file, atomically: true, encoding: .utf8)
        try await library.attachSubtitle(file, to: movie.id)
        playback.reloadSubtitles()
        try await Self.wait(10, "selected cue loaded") { !playback.displayedCues.isEmpty }
        let cue = try XCTUnwrap(playback.displayedCues.first)
        let source = VideoMiningContext(cue: cue, playback: playback, translation: "A cat.")
        let before = playback.time
        let textOnly = await source.prepare(includePicture: false)
        XCTAssertNil(textOnly?.picture)
        let fields = await source.prepare(includePicture: true)
        let picture = try XCTUnwrap(fields?.picture)
        XCTAssertTrue(picture.starts(with: [0xff, 0xd8]))
        let image = try XCTUnwrap(UIImage(data: picture)?.cgImage)
        XCTAssertLessThanOrEqual(max(image.width, image.height), 1280)
        XCTAssertEqual(fields?.sentence, cue.text)
        XCTAssertTrue(fields?.translation.contains("A cat.") == true)
        var sentenceAudio: Data?
        if realClip != nil {
            let recording = await source.sentenceAudio(root: library.root)()
            sentenceAudio = try XCTUnwrap(recording)
        }
        let original = playback.player, surface = playback.videoSurfaceID
        try await AnkiAudioTests.checkVideoCard(XCTUnwrap(fields), audio: sentenceAudio, source: source, playback: playback)
        XCTAssertTrue(playback.player === original)
        XCTAssertEqual(playback.videoSurfaceID, surface)
        XCTAssertFalse(playback.isOpening)
        XCTAssertEqual(playback.time, before, accuracy: 0.1)
        XCTAssertFalse(playback.intendsToPlay)
        playback.play()
        let obsolete = await source.prepare(includePicture: true)
        XCTAssertNil(obsolete)
        let opened = await source.openAnkiMobile { XCTFail("A stale card should not switch apps"); return true }
        XCTAssertFalse(opened)
        try await Self.wait(6, "resumed video") { playback.isPlaying && playback.time > before + 0.5 }
        XCTAssertTrue(playback.player === original)
    }

    @MainActor func testVideoAnkiRejectsChangesWithinTheSamePausedCue() async throws {
        let (playback, movie, library) = try await playing(seconds: 9, source: Self.localMovie)
        playback.pause()
        try await Self.wait(12, "paused test clip") { playback.player.state == .paused && playback.hasVideo }
        let file = library.root.appendingPathComponent("Test.srt")
        try "1\n00:00:00,000 --> 00:00:08,900\n猫です。\n".write(to: file, atomically: true, encoding: .utf8)
        try await library.attachSubtitle(file, to: movie.id)
        playback.reloadSubtitles()
        try await Self.wait(10, "selected cue loaded") { !playback.displayedCues.isEmpty }
        let cue = try XCTUnwrap(playback.displayedCues.first)
        func snapshot() -> VideoMiningContext {
            VideoMiningContext(cue: cue, playback: playback, translation: nil)
        }
        func assertObsolete(_ source: VideoMiningContext) async {
            XCTAssertTrue(playback.displayedCues.contains(cue))
            XCTAssertFalse(source.isCurrent)
            let audio = await source.sentenceAudio(root: library.root)()
            XCTAssertNil(audio)
            let opened = await source.openAnkiMobile { XCTFail("A changed source must not open Anki"); return true }
            XCTAssertFalse(opened)
        }

        let original = snapshot()
        let pausedTitle = "Example · 0:" + String(format: "%02d", Int(playback.time))
        XCTAssertEqual(original.sourceTitle("Example"), pausedTitle)
        let fields = await original.prepare(includePicture: true)
        XCTAssertNotNil(fields?.picture)
        playback.setDelay(-0.1)
        await assertObsolete(original)

        let retimed = snapshot()
        XCTAssertTrue(retimed.isCurrent)
        playback.seek(playback.time + 1)
        let duringSeek = snapshot()
        XCTAssertFalse(duringSeek.isCurrent, "VLC can still show the previous picture")
        try await Self.wait(6, "same-cue seek") { playback.settledSeekRevision != nil }
        await assertObsolete(retimed)
        XCTAssertEqual(original.sourceTitle("Example"), pausedTitle)
        await assertObsolete(duringSeek)
        let repositioned = snapshot()
        XCTAssertTrue(repositioned.isCurrent)
        if Self.localMovie != nil {
            let newFrame = await repositioned.prepare(includePicture: true)
            XCTAssertNotNil(newFrame?.picture)
            XCTAssertFalse(newFrame?.picture == fields?.picture, "The old paused frame survived a seek")
        }

        // Use a two-track SEIUN_REPORT_MOVIE to exercise a real language switch.
        if let alternate = playback.audioChoices.first(where: { !$0.selected }) {
            playback.setAudioTrack(alternate.id)
            XCTAssertEqual(playback.studyAudioTrack?.index, alternate.id)
            XCTAssertEqual(playback.audioChoices.filter(\.selected).map(\.id), [alternate.id])
            await assertObsolete(repositioned)
            let recording = await snapshot().sentenceAudio(root: library.root)()
            XCTAssertNotNil(recording)
            playback.play()
            try await Self.wait(6, "VLC applied the audio track") {
                playback.player.audioTracks.firstIndex(where: { $0.isSelected }) == alternate.id
            }
            playback.suspendForBackground()
            XCTAssertEqual(playback.studyAudioTrack?.index, alternate.id)
        }
        playback.close()
        XCTAssertNil(playback.studyAudioTrack)
        XCTAssertTrue(playback.audioChoices.isEmpty)
    }

    @MainActor func testVideoAnkiHandoffIsOneShotAndPreservesOnlyHealthyPausedFrames() async throws {
        enum Exit: CaseIterable {
            case failed, splitView, dismissed, expiredLaunch, longAbsence, stopped, detached, remoteProgress, normalAfterReturn
        }
        for reason in Exit.allCases {
            let (playback, movie, library) = try await playing(seconds: 12, source: Self.localMovie)
            defer { playback.close() }
            let session = playback.playbackSessionID
            let resume = try XCTUnwrap(VideoPopupResume(pausing: playback))
            try await Self.wait(5, "paused picture") { playback.player.state == .paused && playback.hasVideo }
            let opened = await playback.openAnkiMobile { reason != .failed }
            XCTAssertEqual(opened, reason != .failed)
            if reason == .splitView { playback.restoreAfterBackground() }
            if reason == .dismissed { playback.cancelPendingAnkiSwitch() }
            playback.suspendForBackground(at: .now + .seconds(reason == .expiredLaunch ? 10 : 0))
            switch reason {
            case .normalAfterReturn:
                playback.restoreAfterBackground()
                XCTAssertEqual(playback.playbackSessionID, session)
                playback.suspendForBackground()
            case .stopped:
                playback.player.stop()
                try await Self.wait(5, "stopped decoder") { playback.player.state == .stopped }
            case .detached:
                (playback.player.drawable as? UIView)?.removeFromSuperview()
            case .remoteProgress:
                library.update(movie.id) { $0.position = Versioned(5, date: .now, writer: "book-sync") }
            default: break
            }
            playback.restoreAfterBackground(at: .now + .seconds(reason == .longAbsence ? 180 : 0))
            XCTAssertNotEqual(playback.playbackSessionID, session, "\(reason)")
            resume.resume(playback)
            XCTAssertFalse(playback.intendsToPlay, "\(reason)")
            if reason == .remoteProgress {
                // SwiftUI mounts a new drawable for a changed surface ID. Mirror that
                // here so the replacement decoder has a real destination for its preview.
                let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .flatMap(\.windows).first(where: \.isKeyWindow))
                let replacement = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
                window.addSubview(replacement)
                defer { replacement.removeFromSuperview() }
                playback.draw(in: replacement)
                try await Self.wait(10, "remote place") { playback.player.state == .paused && abs(playback.time - 5) < 0.5 }
                XCTAssertTrue(playback.player.hasVideoOut)
            }
        }
    }

    @MainActor func testVideoAnkiReturnDoesNotResumeOverAnotherAudioOwnerOrHeadphoneRemoval() async throws {
        let (playback, _, _) = try await playing(seconds: 12, source: Self.localMovie)
        let resume = try XCTUnwrap(VideoPopupResume(pausing: playback))
        try await Self.wait(5, "paused picture") { playback.player.state == .paused && playback.hasVideo }
        let session = playback.playbackSessionID
        _ = await playback.openAnkiMobile { true }
        playback.suspendForBackground()
        let owner = UUID()
        LongFormAudioCoordinator.shared.begin(owner: owner) { XCTFail("Resuming over the other player") }
        defer { LongFormAudioCoordinator.shared.end(owner: owner) }
        playback.restoreAfterBackground()
        XCTAssertEqual(playback.playbackSessionID, session)
        resume.resume(playback)
        XCTAssertFalse(playback.intendsToPlay)
        LongFormAudioCoordinator.shared.end(owner: owner)
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        resume.resume(playback)
        XCTAssertFalse(playback.intendsToPlay)
    }

    @MainActor func testReplacingPictureScanWaitsForPriorDecoderTeardown() async throws {
        let scans = VideoPictureDetection()
        var events: [String] = []
        var finish: CheckedContinuation<Void, Never>?
        let first = scans.start {
            events.append("started")
            await withCheckedContinuation { finish = $0 }
            events.append("drained")
        }
        try await Self.wait(3, "first decoder startup") { finish != nil }
        let superseded = scans.start { events.append("superseded") }
        let last = scans.start { events.append("replacement") }
        XCTAssertTrue(first.isCancelled)
        XCTAssertTrue(superseded.isCancelled)
        finish?.resume()
        await last.value
        XCTAssertEqual(events, ["started", "drained", "replacement"])

        let closing = scans.start { events.append("must not start") }
        await scans.cancel()?.value
        XCTAssertTrue(closing.isCancelled)
        XCTAssertEqual(events.last, "replacement")
    }

    @MainActor func testPendingBlackBarScanCannotOverrideANewerPresetOrSession() async throws {
        let (playback, movie, library) = try await playing(seconds: 9, source: Self.localMovie)
        playback.pauseForStudy()
        try await Self.wait(12, "paused output for bar detection") {
            playback.player.state == .paused && playback.hasVideo && playback.player.hasVideoOut
        }
        let completed = try XCTUnwrap(playback.detectPictureCrop())
        await completed.value
        XCTAssertNotNil(playback.pictureStatus)
        XCTAssertNotEqual(playback.pictureStatus, "Could not read a frame from the video.")

        // Deliberately issue all three actions on one main-actor turn. The
        // preset must win even when neither asynchronous request has run.
        let first = try XCTUnwrap(playback.detectPictureCrop())
        let second = try XCTUnwrap(playback.detectPictureCrop())
        XCTAssertTrue(first.isCancelled)
        let preset = PictureCrop.aspect(4.0 / 3.0, frame: playback.videoSize)
        playback.setCrop(preset)
        XCTAssertTrue(second.isCancelled)
        await first.value
        await second.value
        XCTAssertEqual(playback.crop, preset)
        XCTAssertEqual(library.state(for: movie).crop?.value, preset)
        XCTAssertNil(playback.pictureStatus)

        let closing = try XCTUnwrap(playback.detectPictureCrop())
        playback.close()
        await closing.value
        XCTAssertTrue(closing.isCancelled)
        XCTAssertNil(playback.pictureStatus)
        XCTAssertEqual(library.state(for: movie).crop?.value, preset)
    }

    @MainActor func testSnapshotWithMissingVideoOutputFailsWithoutCrashing() {
        let playback = VideoPlaybackController()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        // A real idle VLC player can already report a video output.
        XCTAssertNil(playback.player.media)
        XCTAssertFalse(playback.hasVideo)
        XCTAssertFalse(playback.requestSnapshot(at: url, width: 480, height: 0))
        XCTAssertFalse(playback.requestSnapshot(at: url, width: 720, height: 480))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor func testVideoAnkiJPEGCropsDisplayedPixelsForAllOrientations() async throws {
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("corners.png")
        let encoded = CGSize(width: 160, height: 80)
        let topLeft = PictureCrop(x: 0, y: 0, width: 0.5, height: 0.5)
        func writeCorners(_ size: CGSize, _ colors: [UIColor]) throws {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let frame = UIGraphicsImageRenderer(size: size, format: format).image { context in
                for (i, color) in colors.enumerated() {
                    color.setFill()
                    context.fill(CGRect(x: CGFloat(i % 2) * size.width / 2, y: CGFloat(i / 2) * size.height / 2,
                                        width: size.width / 2, height: size.height / 2))
                }
            }
            try XCTUnwrap(frame.pngData()).write(to: file)
        }
        func check(_ geometry: VideoDisplayGeometry, expectedRGB: [Bool], line: UInt = #line) async throws {
            let jpeg = await VideoMiningContext.picture(at: file, crop: topLeft, geometry: geometry)
            let image = try XCTUnwrap(UIImage(data: try XCTUnwrap(jpeg))?.cgImage)
            XCTAssertEqual(image.width, Int(geometry.size.width / 2), line: line)
            XCTAssertEqual(image.height, Int(geometry.size.height / 2), line: line)
            let sample = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            sample.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let bytes = try XCTUnwrap(sample.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertEqual((0..<3).map { bytes[$0] > 127 }, expectedRGB, "\(geometry)", line: line)
        }

        try writeCorners(encoded, [.red, .green, .blue, .yellow])
        let red = [true, false, false], green = [false, true, false]
        let blue = [false, false, true], yellow = [true, true, false]
        let cases: [(VLCMediaOrientation, [Bool])] = [
            (.topLeft, red), (.topRight, green), (.bottomLeft, blue), (.bottomRight, yellow),
            (.leftTop, red), (.leftBottom, green), (.rightTop, blue), (.rightBottom, yellow)
        ]
        for (orientation, color) in cases {
            try await check(VideoDisplayGeometry(pixels: encoded, orientation: orientation), expectedRGB: color)
        }
        try await check(VideoDisplayGeometry(pixels: encoded, orientation: .rightTop, pixelWidth: 3, pixelHeight: 4),
                        expectedRGB: blue)

        // A decoder that already baked in the rotation should produce the same crop.
        let portrait = VideoDisplayGeometry(pixels: encoded, orientation: .rightTop)
        try writeCorners(portrait.size, [.blue, .red, .yellow, .green])
        try await check(portrait, expectedRGB: blue)
    }

    @MainActor func testVideoAnkiJPEGKeepsOnlyTheSelectedPicture() async throws {
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("frame.png")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 160), format: format).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 160))
        }
        let png = try XCTUnwrap(image.pngData())
        for partial in [png.prefix(png.count / 2), png.dropLast(12), png.dropLast(1)] {
            try partial.write(to: file)
            let capture = await VideoMiningContext.picture(at: file, crop: .full)
            let scan = await PictureBounds.scan(at: file)
            XCTAssertNil(capture)
            XCTAssertNil(scan)
        }
        try png.write(to: file)
        let complete = await PictureBounds.scan(at: file)
        XCTAssertNotNil(complete)
        let jpeg = await VideoMiningContext.picture(at: file, crop: PictureCrop(x: 0.25, y: 0, width: 0.5, height: 1))
        XCTAssertEqual(UIImage(data: try XCTUnwrap(jpeg))?.size, CGSize(width: 200, height: 160))
        try Data("incomplete".utf8).write(to: file)
        let incomplete = await VideoMiningContext.picture(at: file, crop: .full)
        XCTAssertNil(incomplete)
    }
}

extension VideoPlaybackTests {
    @MainActor func testContinueWatchingUsesLatestUnfinishedAvailableEpisodeAndRespectsRewinds() {
        let episodes = (1...4).map { (number: Int) in
            LocalMovie(id: "\(number)", title: "Trip \(number)", bookmark: Data(), addedAt: .now,
                       show: "Trip", episode: number)
        }
        var checkpoints: [String: (time: Double, date: Double)] = [:]
        func resume(missing: Set<String> = []) -> (movie: LocalMovie, time: Double)? {
            VideoLibraryView.resumeEpisode(in: episodes, missing: missing) { movie in
                var state = MovieState(id: movie.id, title: movie.title)
                state.duration = Versioned(90)
                if let point = checkpoints[movie.id] {
                    state.position = Versioned(point.time, date: Date(timeIntervalSince1970: point.date))
                }
                return state
            }
        }
        XCTAssertNil(resume())
        checkpoints = ["1": (50, 100), "2": (75, 200), "3": (89, 300), "4": (0, 400)]
        XCTAssertEqual(resume()?.movie.id, "2")
        XCTAssertEqual(resume(missing: ["2"])?.movie.id, "1")
        XCTAssertNil(resume(missing: ["1", "2"]))
        checkpoints["1"] = (3, 500)
        XCTAssertEqual(resume()?.movie.id, "1")
        XCTAssertEqual(resume()?.time, 3)
        checkpoints = [:]
        XCTAssertNil(resume(), "Switching to an account without progress must remove the shortcut")
    }


}


extension VideoPlaybackTests {
    @MainActor func testSavedVideoTranslationsRespectIdentityImportPriorityAndHistory() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Library")
        let library = VideoLibraryStore(directory: directory)
        let video = root.appendingPathComponent("Episode.mp4")
        let japanese = root.appendingPathComponent("Episode.ja.srt")
        try await VideoTestClip.write(to: video, seconds: 6, framesPerSecond: 6)
        try Self.subtitles.write(to: japanese, atomically: true, encoding: .utf8)
        await library.importURLs([video, japanese])
        let movie = try XCTUnwrap(library.movies.first)
        let track = try XCTUnwrap(library.track(for: movie))
        let first = track.cues[0], second = track.cues[1]
        func saved(_ text: String, _ date: Double, cue: SubtitleCue, movieID: String? = nil,
                   hash: String? = nil, model: String = "saved-model", prompt: String = "explain") -> TranslationEntry {
            TranslationEntry(movieID: movieID ?? movie.id, subtitleHash: hash ?? track.fingerprint, cue: cue,
                             translation: text, model: model, prompt: prompt, createdAt: Date(timeIntervalSince1970: date))
        }
        let a = saved("First variant", 10, cue: first)
        let b = saved("Second variant", 10, cue: first, prompt: "short")
        let expected = a.id > b.id ? a : b
        let old = saved("Older model", 1, cue: first, model: "old-model")
        let previousRevision = library.translationRevision
        try library.save(contentsOf: [
            b, a, old, saved("Another movie", 20, cue: first, movieID: "other"),
            saved("Different subtitles", 21, cue: first, hash: "other-track"),
            saved("Orphan", 22, cue: SubtitleCue(start: 1, end: 2, text: "別")),
            saved("   ", 23, cue: first, prompt: "blank"),
            saved("Cached second", 24, cue: second),
            saved("Imported second", 1, cue: second, model: PretranslatedSRT.model, prompt: PretranslatedSRT.prompt)
        ])
        XCTAssertGreaterThan(library.translationRevision, previousRevision)
        let restored = VideoLibraryStore(directory: directory)
        let imported = try await restored.translatedLines(for: movie, track: track)
        XCTAssertEqual(imported, [second.id: "Imported second"])
        let shown = try await restored.displayTranslations(for: movie, track: track)
        XCTAssertEqual(shown, [first.id: expected.translation, second.id: "Imported second"])
        // A cached model result must not block a non-replacing SRT import.
        let sidecar = root.appendingPathComponent("Episode.translated.srt")
        try "1\n00:00:00,200 --> 00:00:02,800\nImported first".write(to: sidecar, atomically: true, encoding: .utf8)
        try await restored.importTranslations(sidecar, for: movie, replacing: false)
        let after = try await restored.displayTranslations(for: movie, track: track)
        XCTAssertEqual(after, [first.id: "Imported first", second.id: "Imported second"])
        let history = try await VideoTranslationArchive.load(library: restored, movieID: nil)
        XCTAssertEqual(history.rows.count, 6)
        XCTAssertEqual(Set(history.rows.map(\.id)).count, 6)
        XCTAssertEqual(history.rows.first?.translation, "Imported first")
        XCTAssertEqual(history.rows.dropFirst().first?.savedID, expected.id)
        let match = try await history.matching("old-model")
        XCTAssertEqual(match.map(\.translation), ["Older model"])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let exported = try decoder.decode([VideoTranslationArchive.Row].self, from: history.json())
        XCTAssertEqual(exported.map(\.id), history.rows.map(\.id))
        XCTAssertEqual(exported.first { $0.savedID == old.id }?.createdAt, old.createdAt)
    }
}


extension VideoPlaybackTests {
    @MainActor func testFrameTranslationWithoutSubtitlesUsesOnlyTheOriginalPausedVideo() async throws {
        let (playback, _, library) = try await playing(seconds: 9, source: Self.localMovie)
        defer { withExtendedLifetime(library) {} }
        XCTAssertNil(playback.track)
        let source = VideoFrameSource(playback)
        XCTAssertFalse(source.current(playback))
        playback.pauseForStudy()
        try await Self.wait(12, "paused frame for OCR") { playback.player.state == .paused && playback.hasVideo }
        let time = playback.time
        let captured = await source.capture(playback)
        let bytes = try XCTUnwrap(captured)
        XCTAssertTrue(bytes.starts(with: [0xff, 0xd8]))
        XCTAssertNotNil(UIImage(data: bytes))
        XCTAssertEqual(playback.time, time, accuracy: 0.1)
        XCTAssertFalse(playback.intendsToPlay)
        playback.close()
        XCTAssertFalse(source.current(playback))
        let stale = await source.capture(playback)
        XCTAssertNil(stale)
    }

    func testVideoFrameSelectionClampsReverseDragsAndIgnoresAccidentalTaps() {
        let size = CGSize(width: 400, height: 200)
        let area = VideoFrameOCR.selection(from: CGPoint(x: 310, y: 150), to: CGPoint(x: 110, y: 50), in: size)
        XCTAssertEqual(area, CGRect(x: 0.275, y: 0.25, width: 0.5, height: 0.5))
        XCTAssertEqual(VideoFrameOCR.selection(from: .zero, to: CGPoint(x: 500, y: 230), in: size), VideoFrameOCR.full)
        XCTAssertNil(VideoFrameOCR.selection(from: .zero, to: CGPoint(x: 8, y: 100), in: size))
        XCTAssertNil(VideoFrameOCR.selection(from: .zero, to: CGPoint(x: 50, y: 100), in: .zero))
    }

    @MainActor func testVideoFrameRecognitionUsesOnlyTheSelectedPixelsAndKeepsLineBreaks() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 200), format: format).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        }
        let bytes = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        let output = try await VideoFrameOCR.read(bytes, area: CGRect(x: 0.25, y: 0, width: 0.5, height: 0.25)) { crop, mode in
            XCTAssertEqual(crop.width, 200)
            XCTAssertEqual(crop.height, 50)
            XCTAssertEqual(mode, .accurate)
            return ["  日本語 ", " ", "二行目\n"].map { MangaOCR.Line(text: $0, bounds: .zero) }
        }
        XCTAssertEqual(output, "日本語\n二行目")
        let none = try await VideoFrameOCR.read(bytes, area: .zero) { _, _ in
            XCTFail("An empty selection must never expand to the whole image.")
            return []
        }
        XCTAssertTrue(none.isEmpty)
    }
}


extension VideoPlaybackTests {
    @MainActor func testLocalSubtitleTranslationUsesCueIDsAndRejectsMixedBatches() async throws {
        typealias Local = VideoLocalTranslation
        let srt = Self.subtitles + "\n\n3\n00:00:06,000 --> 00:00:07,000\n♪ …"
        let track = try SubtitleTrack(data: Data(srt.utf8), filename: "Lines.srt")
        let inputs = try await Local.inputs(for: track, cueID: nil, existing: [:])
        XCTAssertEqual(inputs.map(\.cue.id), Array(track.cues.prefix(2)).map(\.id))
        let first = try XCTUnwrap(inputs.first), second = try XCTUnwrap(inputs.last)
        XCTAssertTrue(second.text.contains("学校"))
        XCTAssertFalse(second.text.contains("がっこう"))
        let missing = try await Local.inputs(for: track, cueID: nil, existing: [first.cue.id: "Saved"])
        XCTAssertEqual(missing.map(\.cue.id), [second.cue.id])
        let a = Local.Reply(id: first.cue.id, text: " Cats ")
        let b = Local.Reply(id: second.cue.id, text: "School")
        let entries = try Local.entries([b, a], for: inputs, movieID: "movie", fingerprint: track.fingerprint)
        XCTAssertEqual(entries.map(\.cueID), inputs.map(\.cue.id))
        XCTAssertEqual(entries.map(\.translation), ["Cats", "School"])
        XCTAssertTrue(entries.allSatisfy { $0.model == Local.model && $0.subtitleHash == track.fingerprint })
        for replies in [[a], [a, a], [a, Local.Reply(id: "old", text: "No")],
                        [a, Local.Reply(id: nil, text: "No")], [a, Local.Reply(id: b.id, text: "  ")]] {
            XCTAssertThrowsError(try Local.entries(replies, for: inputs, movieID: "movie", fingerprint: track.fingerprint))
        }
    }

    @MainActor func testLocalSubtitleTranslationCancelsResumesAndProtectsImportedLines() async throws {
        typealias Local = VideoLocalTranslation
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VideoLibraryStore(directory: root.appendingPathComponent("Library"))
        let video = root.appendingPathComponent("Episode.mp4")
        let japanese = root.appendingPathComponent("Episode.ja.srt")
        try await VideoTestClip.write(to: video, seconds: 22, framesPerSecond: 3)
        let srt = (1...20).map { i in
            String(format: "%d\n00:00:%02d,000 --> 00:00:%02d,900\n猫%d\n", i, i, i, i)
        }.joined(separator: "\n")
        try srt.write(to: japanese, atomically: true, encoding: .utf8)
        await library.importURLs([video, japanese])
        let movie = try XCTUnwrap(library.movies.first)
        let track = try XCTUnwrap(library.track(for: movie))
        let first = try XCTUnwrap(track.cues.first)
        let last = try XCTUnwrap(track.cues.last)
        let sidecar = root.appendingPathComponent("Episode.translated.srt")
        try "1\n00:00:01,000 --> 00:00:01,900\nImported".write(to: sidecar, atomically: true, encoding: .utf8)
        let single = try await Local.run(library: library, movie: movie, track: track, cueID: first.id) { batch in
            XCTAssertEqual(batch.map(\.cue.id), [first.id])
            try await library.importTranslations(sidecar, for: movie)
            return [Local.Reply(id: first.id, text: "Too late")]
        }
        XCTAssertEqual(single.selected, "Imported")
        XCTAssertEqual(single.saved, 0)
        XCTAssertTrue(library.translations.isEmpty)
        let selected = try await Local.run(library: library, movie: movie, track: track, cueID: last.id) { batch in
            XCTAssertEqual(batch.map(\.cue.id), [last.id])
            return [Local.Reply(id: last.id, text: "Last")]
        }
        XCTAssertEqual(selected.selected, "Last")
        XCTAssertEqual(selected.saved, 1)
        var active = true
        var batches = 0
        var batchSaves = [Int]()
        do {
            _ = try await Local.run(library: library, movie: movie, track: track, cueID: nil,
                                    active: { active }, savedBatch: { batchSaves.append($0) }) { batch in
                batches += 1
                XCTAssertFalse(batch.contains { $0.cue.id == first.id || $0.cue.id == last.id })
                if batches == 2 { active = false }
                return batch.reversed().map { Local.Reply(id: $0.cue.id, text: "First pass") }
            }
            XCTFail("A cancelled selection must not save its late response")
        } catch is CancellationError {}
        XCTAssertTrue(library.translations.isEmpty)
        XCTAssertTrue(library.dirtyTranslations.isEmpty)
        let partial = try await library.localTranslations(for: movie, track: track)
        let saved = partial.count
        XCTAssertEqual(batchSaves, [saved - 1], "Only lines committed by the interrupted request count")
        XCTAssertGreaterThan(saved, 1)
        XCTAssertLessThan(saved, track.cues.count - 1)
        let resumed = try await Local.run(library: library, movie: movie, track: track, cueID: nil) { batch in
            batch.map { Local.Reply(id: $0.cue.id, text: "Resumed") }
        }
        XCTAssertEqual(resumed.saved, track.cues.count - saved - 1)
        let reopened = VideoLibraryStore(directory: library.root)
        XCTAssertTrue(reopened.translations.isEmpty)
        XCTAssertTrue(reopened.dirtyTranslations.isEmpty)
        let local = try await reopened.localTranslations(for: movie, track: track)
        XCTAssertEqual(local.count, track.cues.count - 1)
        XCTAssertNil(local[first.id])
        XCTAssertEqual(local[last.id]?.translation, "Last")
        let files = try FileManager.default.contentsOfDirectory(atPath: library.root.appendingPathComponent("LocalSubtitleTranslations").path)
        XCTAssertEqual(files.filter { $0.hasSuffix(".json") }.count, 1)
        let imported = try await reopened.translatedLines(for: movie, track: track)
        XCTAssertEqual(imported, [first.id: "Imported"])
        let history = try await VideoTranslationArchive.load(library: reopened, movieID: movie.id)
        XCTAssertEqual(history.rows.count, track.cues.count)
        XCTAssertEqual(history.rows.filter { $0.model == Local.model }.count, local.count)
        XCTAssertEqual(history.rows.last?.savedID, local[last.id]?.id)
        let visible = try await reopened.displayTranslations(for: movie, track: track)
        XCTAssertEqual(visible.count, track.cues.count)
        XCTAssertEqual(visible[first.id], "Imported")
        XCTAssertEqual(visible[last.id], "Last")
        let again = try await Local.run(library: library, movie: movie, track: track, cueID: nil) { _ in
            XCTFail("A complete track must never request a model")
            return []
        }
        XCTAssertEqual(again.saved, 0)
        try Self.subtitles.write(to: japanese, atomically: true, encoding: .utf8)
        try await library.attachSubtitle(japanese, to: movie.id)
        let replacement = try XCTUnwrap(library.track(for: movie))
        let before = try await library.localTranslations(for: movie, track: replacement)
        XCTAssertTrue(before.isEmpty)
        do {
            _ = try await Local.run(library: library, movie: movie, track: replacement, cueID: nil) { batch in
                try srt.write(to: japanese, atomically: true, encoding: .utf8)
                try await library.attachSubtitle(japanese, to: movie.id)
                return batch.map { Local.Reply(id: $0.cue.id, text: "Stale") }
            }
            XCTFail("A new track must invalidate the old batch")
        } catch Local.Failure.changed {}
        let after = try await library.localTranslations(for: movie, track: replacement)
        XCTAssertEqual(after, before)
        XCTAssertTrue(library.translations.isEmpty)
        XCTAssertTrue(library.dirtyTranslations.isEmpty)
    }
}

extension VideoPlaybackTests {
    @MainActor func testVideoStreakCreditsPlaybackEndingExactlyAtMidnightToYesterday() {
        let midnight = Calendar.current.startOfDay(for: .now)
        var date = midnight.addingTimeInterval(-60)
        let study = MediaStudy(wallClock: { date })
        study.setGoalMinutes(1)
        for tick in 0..<60 {
            study.sample(playing: true, cues: [], time: Double(tick), now: Double(tick))
            date.addTimeInterval(1)
        }
        study.finish(now: 60)
        XCTAssertEqual(study.streak().current, 1)
        XCTAssertEqual(study.streak().todaySeconds, 0)
        XCTAssertEqual(study.recent(days: 1, now: midnight).watched, 0)
        XCTAssertEqual(study.recent(days: 2, now: midnight).watched, 60)
    }

    @MainActor func testVideoStreakAdoptsLegacyCountsAndChangesOnlyTodaysGoal() throws {
        struct Legacy: Encodable {
            let lifetime: MediaStudyCounts
            let days: [Date: MediaStudyCounts]
        }
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("VideoStudy.json")
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        let before = try XCTUnwrap(calendar.date(byAdding: .day, value: -2, to: today))
        var now = today.addingTimeInterval(3600)
        let counts = MediaStudyCounts(watched: 600, studied: 1200, lookups: 20)
        let original = Legacy(lifetime: MediaStudyCounts(watched: 1800, studied: 3600, lookups: 60),
                              days: [before: counts, yesterday: counts, today: counts])
        try JSONEncoder().encode(original).write(to: file)
        let study = MediaStudy(wallClock: { now })
        study.load(from: file)
        XCTAssertNil(study.warning)
        XCTAssertEqual(study.goalMinutes, 10)
        XCTAssertEqual(study.streak().current, 3)
        study.setGoalMinutes(15)
        XCTAssertEqual(study.streak().todaySeconds, 600, "Paused study must never count as listening")
        XCTAssertEqual(study.streak().todayGoal, 900)
        XCTAssertEqual(study.streak().current, 2, "There is still time to meet today's higher goal")
        XCTAssertEqual(study.streak().longest, 2)
        study.finish()
        now = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: now))
        let reopened = MediaStudy(wallClock: { now })
        reopened.load(from: file)
        XCTAssertNil(reopened.warning)
        XCTAssertEqual(reopened.goalMinutes, 15)
        XCTAssertEqual(reopened.lifetime, original.lifetime)
        XCTAssertEqual(reopened.recent(days: 3, now: today), original.lifetime)
        reopened.setGoalMinutes(0)
        XCTAssertEqual(reopened.goalMinutes, 1)
        XCTAssertEqual(reopened.streak().todayGoal, 60)
        XCTAssertEqual(reopened.streak().current, 0, "Lowering the goal must not restore yesterday")
        XCTAssertEqual(reopened.streak().longest, 2)
        XCTAssertEqual(reopened.streak().qualifyingDays, 2)
        reopened.setGoalMinutes(601)
        XCTAssertEqual(reopened.goalMinutes, 600)
        reopened.finish()
    }

    @MainActor func testMediaDaysKeepTheirDatesAfterTravellingWestAndEast() throws {
        struct Legacy: Encodable {
            let lifetime: MediaStudyCounts
            let days: [Date: MediaStudyCounts]
        }
        let home = NSTimeZone.default
        defer { NSTimeZone.default = home }
        func travel(to zone: String) throws -> Calendar {
            NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: zone))
            XCTAssertEqual(Calendar.current.timeZone.identifier, zone)
            return Calendar.current
        }
        let counts = MediaStudyCounts(watched: 600, studied: 600)
        for legacy in [true, false] {
            let directory = try Self.folder()
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = directory.appendingPathComponent("VideoStudy.json")
            var calendar = try travel(to: "Asia/Tokyo")
            var now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 20)))
            let days = [8, 9, 10].compactMap { calendar.date(from: DateComponents(year: 2026, month: 6, day: $0)) }
            if legacy {
                try JSONEncoder().encode(Legacy(lifetime: MediaStudyCounts(watched: 1800, studied: 1800),
                                                days: Dictionary(uniqueKeysWithValues: days.map { ($0, counts) }))).write(to: file)
            }
            let study = MediaStudy(wallClock: { now })
            study.load(from: file)
            if legacy {
                XCTAssertNil(study.warning)
                study.setGoalMinutes(9) // writes the file again, still at home
            } else {
                for day in days {
                    now = day.addingTimeInterval(20 * 3600)
                    for tick in 0...600 { study.sample(playing: true, cues: [], time: Double(tick), now: Double(tick)) }
                    study.finish(now: 600)
                }
            }
            study.finish()
            XCTAssertEqual(study.streak().current, 3)
            for zone in ["America/Los_Angeles", "Pacific/Auckland", "Asia/Tokyo"] {
                calendar = try travel(to: zone)
                now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 11, hour: 9)))
                let abroad = MediaStudy(wallClock: { now })
                abroad.load(from: file)
                XCTAssertNil(abroad.warning)
                XCTAssertEqual(abroad.dailyCounts.keys.sorted().map { calendar.component(.day, from: $0) }, [8, 9, 10], zone)
                XCTAssertEqual(abroad.dailyCounts.values.map(\.watched), [600, 600, 600], zone)
                XCTAssertEqual(abroad.streak().current, 3, zone)
            }
        }
    }

    /// Days stored as instants by earlier versions, and first opened by this one after a journey.
    /// The date chosen then is written back, so a wrong one would stay wrong.
    @MainActor func testEarlierMediaDaysKeepTheirDatesWhenFirstOpenedAbroad() throws {
        struct Legacy: Encodable {
            let lifetime: MediaStudyCounts
            let days: [Date: MediaStudyCounts]
        }
        let previous = NSTimeZone.default
        defer { NSTimeZone.default = previous }
        let counts = MediaStudyCounts(watched: 600, studied: 600)
        let zones = ["Asia/Tokyo", "Pacific/Auckland", "America/Los_Angeles", "Europe/London", "Asia/Kolkata"]
        for home in zones {
            NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: home))
            let days = [8, 9, 10].compactMap { Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: $0)) }
            for away in zones {
                NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: away))
                let directory = try Self.folder()
                defer { try? FileManager.default.removeItem(at: directory) }
                let file = directory.appendingPathComponent("VideoStudy.json")
                try JSONEncoder().encode(Legacy(lifetime: MediaStudyCounts(watched: 1800, studied: 1800),
                                                days: Dictionary(uniqueKeysWithValues: days.map { ($0, counts) }))).write(to: file)
                let study = MediaStudy()
                study.load(from: file)
                XCTAssertNil(study.warning)
                XCTAssertEqual(study.dailyCounts.keys.sorted().map { Calendar.current.component(.day, from: $0) }, [8, 9, 10], "\(home) to \(away)")
            }
        }
    }

    /// The app can stay open through a journey. Nine in the morning on the 10th in Tokyo is the 9th
    /// in Los Angeles.
    @MainActor func testStudyAfterAFlightCountsForTheDateOnTheClock() throws {
        let previous = NSTimeZone.default, directory = try Self.folder()
        defer { NSTimeZone.default = previous; try? FileManager.default.removeItem(at: directory) }
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        var now = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 9)))
        let study = MediaStudy(wallClock: { now })
        study.load(from: directory.appendingPathComponent("VideoStudy.json"))
        for tick in 0...60 { study.sample(playing: true, cues: [], time: Double(tick), now: Double(tick)) }
        study.finish(now: 60)
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        now.addTimeInterval(3600)
        for tick in 100...160 { study.sample(playing: true, cues: [], time: Double(tick), now: Double(tick)) }
        study.finish(now: 160)
        let days = study.dailyCounts.map { (day: Calendar.current.component(.day, from: $0.key), watched: $0.value.watched) }
        XCTAssertEqual(days.sorted { $0.day < $1.day }.map(\.day), [9, 10])
        XCTAssertEqual(days.map(\.watched), [60, 60])
    }

    @MainActor func testVideoStreakSurvivesMonthlyRolloverReloadAndAMissedDay() throws {
        let directory = try Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("VideoStudy.json")
        let calendar = Calendar.current
        var now = calendar.startOfDay(for: .now).addingTimeInterval(12 * 3600)
        let study = MediaStudy(wallClock: { now })
        study.load(from: file)
        study.setGoalMinutes(1)
        for index in 1...370 {
            if index > 1 { now = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: now)) }
            for tick in 0..<60 { study.sample(playing: true, cues: [], time: Double(tick), now: Double(tick)) }
            study.finish(now: 60)
            XCTAssertEqual(study.streak().current, index)
        }
        XCTAssertEqual(study.recent(days: 30, now: now).watched, 1800)
        XCTAssertEqual(study.recent(days: 90, now: now).watched, 5400)
        XCTAssertEqual(study.lifetime.watched, 22200)
        let reopened = MediaStudy(wallClock: { now })
        reopened.load(from: file)
        XCTAssertNil(reopened.warning)
        XCTAssertEqual(reopened.dailyCounts.count, 366)
        XCTAssertEqual(reopened.streak().current, 370)
        XCTAssertEqual(reopened.streak().qualifyingDays, 370)
        now = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: now))
        XCTAssertEqual(reopened.streak().current, 370)
        XCTAssertEqual(reopened.streak().todaySeconds, 0)
        now = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: now))
        XCTAssertEqual(reopened.streak().current, 0)
        XCTAssertEqual(reopened.streak().longest, 370)
    }
}

extension VideoPlaybackTests {
    func testVideoSentencePaddingClampsToTheMovieAndRejectsOversizedClips() throws {
        let minute = try XCTUnwrap(SentenceAudioClip(videoCue: SubtitleCue(start: 0.502, end: 59.502, text: "駅"),
                                                     delay: 0.35, duration: nil))
        XCTAssertEqual(minute.range.duration.seconds, 60)
        XCTAssertNil(SentenceAudioClip(videoCue: SubtitleCue(start: 0.502, end: 59.503, text: "駅"),
                                       delay: 0.35, duration: nil))
        XCTAssertNil(SentenceAudioClip(videoCue: SubtitleCue(start: 0.1, end: 0.4, text: "駅"),
                                       delay: -0.6, duration: 2))
        let cue = SubtitleCue(start: 1, end: 2.5, text: "駅")
        let clip = try XCTUnwrap(SentenceAudioClip(videoCue: cue, delay: 0.2, duration: 90))
        XCTAssertEqual(clip.range.start.seconds, 0.7, accuracy: 0.001)
        XCTAssertEqual(clip.range.end.seconds, 3.2, accuracy: 0.001)
        func available(_ start: Double, _ end: Double) -> CMTimeRange {
            CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                        end: CMTime(seconds: end, preferredTimescale: 48_000))
        }
        XCTAssertTrue(clip.containsLine(in: available(1.2, 2.7)))
        XCTAssertFalse(clip.containsLine(in: available(0.7, 1.1)))
        XCTAssertFalse(clip.containsLine(in: available(1.22, 3.2)))
        XCTAssertFalse(clip.containsLine(in: available(0.7, 2.66)))
        let short = try XCTUnwrap(SentenceAudioClip(videoCue: cue, delay: -0.8, duration: 1.9))
        XCTAssertEqual(short.range.start.seconds, 0, accuracy: 0.001)
        XCTAssertEqual(short.range.end.seconds, 1.9, accuracy: 0.001)
        XCTAssertEqual(short.lead, 0.2, accuracy: 0.001)
        XCTAssertEqual(short.tail, 0.2, accuracy: 0.001)
        XCTAssertNil(SentenceAudioClip(videoCue: cue, delay: .nan, duration: nil))
        XCTAssertNil(SentenceAudioClip(videoCue: SubtitleCue(start: 1, end: 80, text: "駅"), delay: 0, duration: nil))
    }
}

extension VideoPlaybackTests {
    @MainActor func testPlayerKeysRespectLookupAndTextInputOnIPad() throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let keys = VideoPlayerKeyCommands.KeyView()
        var actions = [String]()
        keys.enabled = true
        keys.seek = { actions.append("seek\($0)") }
        keys.previousSubtitle = { actions.append("replay") }
        func bindings(_ close: (() -> Void)?) -> VideoPlayerKeyCommands.PlayerActions {
            .init(toggle: { actions.append("toggle") }, translate: { actions.append("translate") },
                  step: { actions.append("step\($0)") }, dismissLookup: close)
        }
        keys.player = bindings(nil)
        window.addSubview(keys)
        defer { keys.removeFromSuperview() }
        XCTAssertTrue(keys.isFirstResponder)
        let commands = try XCTUnwrap(keys.keyCommands)
        func send(_ command: UIKeyCommand) throws {
            let action = try XCTUnwrap(command.action)
            XCTAssertTrue(UIApplication.shared.sendAction(action, to: keys, from: command, for: nil))
        }
        let inputs = ["x", " ", "b", UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow,
                      UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow]
        for input in inputs {
            let command = try XCTUnwrap(commands.first { $0.input == input })
            XCTAssertTrue(command.wantsPriorityOverSystemBehavior)
            XCTAssertTrue(command.modifierFlags.isEmpty)
            try send(command)
        }
        XCTAssertEqual(actions, ["translate", "toggle", "replay", "seek-1", "seek1", "step-1", "step1"])
        actions.removeAll()
        keys.player = bindings { actions.append("close") }
        let lookup = try XCTUnwrap(keys.keyCommands)
        XCTAssertEqual(Set(lookup.compactMap(\.input)), Set(["x", " ", UIKeyCommand.inputEscape]))
        for command in commands where command.input != " " { try send(command) }
        try send(XCTUnwrap(lookup.first { $0.input == UIKeyCommand.inputEscape }))
        XCTAssertEqual(actions, ["translate", "close"], "Ignore transport commands left over from before the lookup")

        let field = UITextField()
        field.inputView = UIView()
        window.addSubview(field)
        defer { field.resignFirstResponder(); field.removeFromSuperview() }
        XCTAssertTrue(field.becomeFirstResponder())
        keys.updateFocus()
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertNil(keys.keyCommands)
        let x = try XCTUnwrap(commands.first { $0.input == "x" })
        try send(x)
        XCTAssertEqual(actions, ["translate", "close"])
        field.resignFirstResponder()
        keys.updateFocus()
        XCTAssertTrue(keys.isFirstResponder)
        keys.enabled = false
        try send(x)
        XCTAssertEqual(actions, ["translate", "close"])
    }

    @MainActor func testPlayerCommandsSuspendDuringScrubbingMenusAndSubtitleImport() throws {
        final class MenuButton: UIButton {
            var menuOpen = false
            override var isHeld: Bool { menuOpen }
        }
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let keys = VideoPlayerKeyCommands.KeyView()
        let menu = MenuButton()
        window.addSubview(menu)
        window.addSubview(keys)
        defer { keys.removeFromSuperview(); menu.removeFromSuperview() }
        var actions = 0
        keys.seek = { _ in actions += 1 }
        keys.previousSubtitle = { actions += 1 }
        keys.player = .init(toggle: { actions += 1 }, translate: { actions += 1 },
                            step: { _ in actions += 1 }, dismissLookup: nil)
        func update(scrubbing: Bool = false, pending: Bool = false, importing: Bool = false, panel: Bool = false) {
            keys.enabled = VideoPlayerView.allowsPlayerCommands(scrubbing: scrubbing, pendingSubtitleImport: pending,
                                                                importingSubtitle: importing, panelPresented: panel)
            keys.updateFocus()
        }
        update()
        let cached = try XCTUnwrap(keys.keyCommands)
        XCTAssertTrue(cached.contains { $0.input == UIKeyCommand.inputRightArrow })
        func sendCached() throws {
            for command in cached {
                let selector = try XCTUnwrap(command.action)
                XCTAssertTrue(UIApplication.shared.sendAction(selector, to: keys, from: command, for: nil))
            }
        }
        func assertBlocked(file: StaticString = #filePath, line: UInt = #line) throws {
            XCTAssertNil(keys.keyCommands, file: file, line: line)
            try sendCached()
            XCTAssertEqual(actions, 0, file: file, line: line)
        }

        update(scrubbing: true)
        try assertBlocked()
        update()
        XCTAssertTrue(keys.isFirstResponder)
        // A native menu can open while the player still owns first responder.
        menu.menuOpen = true
        try assertBlocked()
        menu.menuOpen = false
        update(panel: true)
        try assertBlocked()
        update(pending: true)
        try assertBlocked()
        update(importing: true)
        try assertBlocked()
        update()
        try sendCached()
        XCTAssertEqual(actions, cached.count)
    }

    @MainActor func testPlayerPhysicalKeysKeepSystemShortcutsFree() {
        let key = VideoPlayerKeyCommands.KeyView.hardwareInput
        XCTAssertEqual(key(.keyboardX, []), "x")
        XCTAssertEqual(key(.keyboardX, .alphaShift), "x")
        XCTAssertEqual(key(.keyboardB, []), "b")
        XCTAssertEqual(key(.keyboardSpacebar, []), " ")
        XCTAssertEqual(key(.keyboardEscape, []), UIKeyCommand.inputEscape)
        XCTAssertEqual(key(.keyboardUpArrow, []), UIKeyCommand.inputUpArrow)
        XCTAssertEqual(key(.keyboardDownArrow, []), UIKeyCommand.inputDownArrow)
        XCTAssertEqual(key(.keypadEnter, []), "\r")
        for modifier in [UIKeyModifierFlags.command, .control, .alternate, .shift] {
            XCTAssertNil(key(.keyboardX, modifier))
            XCTAssertNil(key(.keyboardSpacebar, modifier))
        }
        XCTAssertNil(key(.keyboardA, []))
    }

    @MainActor func testModalCommandsRouteReturnAndKeypadEnterButNeverTransportSeek() throws {
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let view = VideoPlayerKeyCommands.KeyView()
        var steps: [Int] = [], plays = 0, closes = 0
        view.enabled = true
        view.translationPlay = { plays += 1 }
        view.translationClose = { closes += 1 }
        view.seek = { steps.append($0) }
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        let commands = try XCTUnwrap(view.keyCommands)
        XCTAssertFalse(commands.contains { [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow, "b"].contains($0.input ?? "") })
        for key in [UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow, "\r", "\u{3}", "x", UIKeyCommand.inputEscape] {
            let command = try XCTUnwrap(commands.first { $0.input == key })
            XCTAssertTrue(command.wantsPriorityOverSystemBehavior)
            let action = try XCTUnwrap(command.action)
            XCTAssertTrue(UIApplication.shared.sendAction(action, to: view, from: command, for: nil))
        }
        XCTAssertEqual(plays, 2)
        XCTAssertEqual(closes, 2)
        XCTAssertEqual(steps, [-1, 1])
        view.enabled = false
        XCTAssertNil(view.keyCommands)
    }
}

extension VideoPlaybackTests {
    /// A one-character particle between wrapped definitions used to get two solid bars.
    @MainActor func testStudyTableWithUnevenRowsAtPhoneAndTabletWidths() async throws {
        let markdown = """
        I walked through the park on my way home.
        | Word | Reading | Romaji | Meaning |
        |---|---|---|---|
        | ちょっと | ちょっと | chotto | for a little while, casually |
        | 国立公園 | こくりつこうえん | kokuritsu kōen | national park, a protected area with walking trails |
        | を | を | o | route taken |
        | 歩いて帰る | あるいてかえる | aruite kaeru | walk home instead of taking the bus |
        | だけ | だけ | dake | only |
        **Grammar:** を marks the route taken.
        """
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.isHidden = false
        defer { window.isHidden = true }
        for (width, scale): (CGFloat, Double) in [(340, 1), (488, 1), (730, 1), (488, 1.35)] {
            let host = UIHostingController(rootView: VideoStudyNotes(markdown: markdown)
                .modifier(CardFont(style: .body)).environment(\.cardFontScale, scale)
                .frame(width: width, alignment: .leading)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(Color.black).environment(\.colorScheme, .dark))
            parent.addChild(host)
            parent.view.addSubview(host.view)
            host.didMove(toParent: parent)
            defer {
                host.willMove(toParent: nil)
                host.view.removeFromSuperview()
                host.removeFromParent()
            }
            host.view.frame = CGRect(x: 0, y: 0, width: width, height: 680)
            host.view.layoutIfNeeded()
            func tableScroll(_ view: UIView) -> UIScrollView? {
                if let scroll = view as? UIScrollView { return scroll }
                for child in view.subviews {
                    if let scroll = tableScroll(child) { return scroll }
                }
                return nil
            }
            // Textual receives its viewport after the first SwiftUI layout pass.
            var previous = CGSize.zero
            var stable = 0
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(40))
                guard let scroll = tableScroll(host.view), scroll.contentSize.height > 0 else { continue }
                stable = previous == scroll.contentSize ? stable + 1 : 0
                previous = scroll.contentSize
                if stable == 3 { break }
            }
            let scroll = try XCTUnwrap(tableScroll(host.view))
            XCTAssertEqual(stable, 3)
            XCTAssertEqual(scroll.bounds.width, width, accuracy: 1)
            if scale == 1 {
                XCTAssertLessThanOrEqual(scroll.contentSize.width, width + 1)
            } else {
                let end = scroll.contentSize.width - width
                XCTAssertGreaterThan(end, 0)
                scroll.setContentOffset(CGPoint(x: end, y: 0), animated: false)
                XCTAssertEqual(scroll.contentOffset.x, end, accuracy: 1)
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let name = "Vocabulary-\(Int(width))-\(Int(scale * 100))"
            let shot = XCTAttachment(image: image)
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
            let pixelsWide = Int(width), height = Int(image.size.height)
            let context = try XCTUnwrap(CGContext(data: nil, width: pixelsWide, height: height,
                bitsPerComponent: 8, bytesPerRow: pixelsWide, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            context.draw(try XCTUnwrap(image.cgImage), in: host.view.bounds)
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var band = 0, longestBand = 0, textRows = 0
            for y in 0..<height {
                let row = UnsafeBufferPointer(start: pixels + y * pixelsWide, count: pixelsWide)
                if row.contains(where: { $0 > 150 }) { textRows += 1 }
                band = row.count(where: { $0 > 30 }) > pixelsWide * 4 / 5 ? band + 1 : 0
                longestBand = max(longestBand, band)
            }
            XCTAssertGreaterThan(textRows, 80, "Missing table in \(name)")
            XCTAssertLessThanOrEqual(longestBand, 1, "Thick row separators in \(name)")
        }
    }
}

extension VideoPlaybackTests {
    @MainActor func testSkipIntroChecksLiveTrackOffsetReentryAndNaturalExpiry() async throws {
        let source: URL
        if let real = ProcessInfo.processInfo.environment["SEIUN_INTRO_MOVIE"] {
            source = URL(fileURLWithPath: real)
        } else {
            let root = try Self.folder()
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            source = root.appendingPathComponent("Episode.mp4")
            try await VideoTestClip.write(to: source, seconds: 200, framesPerSecond: 6)
        }
        let (playback, _, library) = try await playing(seconds: 200, source: source)
        defer { withExtendedLifetime(library) {} }
        let data = """
        1
        00:00:10,000 --> 00:00:14,000
        ♪～

        2
        00:01:35,000 --> 00:01:40,000
        ～♪

        3
        00:01:40,500 --> 00:01:43,000
        こんにちは。

        4
        00:03:00,000 --> 00:03:01,000
        さようなら。
        """
        let track = try SubtitleTrack(data: Data(data.utf8), filename: "episode.srt")
        playback.pause()
        try await Self.wait(5, "initial pause") { !playback.isPlaying && playback.hasVideo }
        playback.track = track
        XCTAssertNil(playback.introOffer)
        playback.seek(35)
        try await Self.wait(8, "opening after seek") { playback.introOffer != nil }
        let old = try XCTUnwrap(playback.introOffer)
        XCTAssertEqual(old.target, 100)
        playback.setDelay(1.5)
        playback.skipIntro(old)
        XCTAssertEqual(playback.settledSeekRevision, old.revision)
        let shifted = try XCTUnwrap(playback.introOffer)
        XCTAssertEqual(shifted.target, 101.5)
        playback.track = nil
        playback.skipIntro(shifted)
        XCTAssertEqual(playback.settledSeekRevision, old.revision)
        XCTAssertNil(playback.introOffer)
        playback.track = track
        playback.skipIntro(shifted)
        playback.skipIntro(shifted)
        try await Self.wait(8, "one paused skip") { playback.settledSeekRevision != nil }
        XCTAssertEqual(playback.settledSeekRevision, old.revision + 1)
        XCTAssertFalse(playback.intendsToPlay)
        XCTAssertEqual(playback.time, 101.5, accuracy: 0.25)
        XCTAssertNil(playback.introOffer)
        playback.seek(99)
        try await Self.wait(8, "re-entry into closing marker") { playback.introOffer != nil }
        playback.skipIntro(shifted)
        XCTAssertEqual(playback.settledSeekRevision, old.revision + 2)
        playback.play()
        try await Self.wait(10, "end of opening without tapping") { playback.time > 102 }
        XCTAssertNil(playback.introOffer)
        XCTAssertTrue(playback.intendsToPlay)
        XCTAssertNil(playback.error)
    }
}
