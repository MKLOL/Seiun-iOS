// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG && SEIUN_MAC_BUILD
import AVFoundation
import ImageIO
import ViewerCore
import VLCKit
import XCTest
@testable import Sui_Manga

nonisolated final class StudyFrameTests: XCTestCase {
    private func brightness(_ image: CGImage) throws -> Int {
        let gray = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        gray.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(try XCTUnwrap(gray.data).load(as: UInt8.self))
    }

    /// There is no player or window. Export out of order to catch accidentally
    /// recycling the first frame or using the last sampled time.
    func testDeferredJPEGUsesExactCueTimeAndSavedDisplayCrop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = media.appendingPathComponent("Ramp.mp4")
        try await VideoTestClip.write(to: source, seconds: 2)
        let movie = LocalMovie(id: try ContentHash.movie(at: source), title: "Ramp", bookmark: Data(),
                               localVideoFile: source.lastPathComponent, addedAt: Date())
        let geometry = StudyFrameGeometry(VideoDisplayGeometry(pixels: CGSize(width: 256, height: 144)))
        let stored = try JSONDecoder().decode(StudyFrameGeometry.self, from: JSONEncoder().encode(geometry))

        func image(_ time: Double, _ crop: PictureCrop = .full) async throws -> CGImage {
            let result = await StudyFrameCapture.jpeg(movie: movie, root: root, time: time, crop: crop, geometry: stored)
            let data = try XCTUnwrap(result)
            XCTAssertTrue(data.starts(with: [0xff, 0xd8]))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        }

        let late = try await image(1.625)
        let early = try await image(0.125)
        let middle = try await image(0.875, PictureCrop(x: 0.25, y: 0, width: 0.5, height: 1))
        XCTAssertEqual(early.width, 256)
        XCTAssertEqual(early.height, 144)
        XCTAssertEqual(middle.width, early.width / 2)
        XCTAssertEqual(middle.height, early.height)
        XCTAssertEqual(late.width, early.width)
        // The first two requests by timestamp share a keyframe. A fast seek
        // to the nearest preceding keyframe would return the same grey.
        let low = try brightness(early), mid = try brightness(middle), high = try brightness(late)
        XCTAssertGreaterThan(mid - low, 20)
        XCTAssertGreaterThan(high - mid, 20)
    }

    func testDeferredJPEGRejectsReplacedMovieAndInvalidTimes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try XCTUnwrap(Bundle.main.url(forResource: "Seiun Sample", withExtension: "mp4"))
        let source = media.appendingPathComponent("Sample.mp4")
        try FileManager.default.copyItem(at: sample, to: source)
        let geometry = StudyFrameGeometry(VideoDisplayGeometry(pixels: .zero))
        let old = LocalMovie(id: String(repeating: "0", count: 64), title: "Other", bookmark: Data(),
                             localVideoFile: source.lastPathComponent, addedAt: Date())
        let replacement = await StudyFrameCapture.jpeg(movie: old, root: root, time: 1, crop: .full, geometry: geometry)
        XCTAssertNil(replacement)
        let movie = LocalMovie(id: try ContentHash.movie(at: source), title: "Sample", bookmark: Data(),
                               localVideoFile: source.lastPathComponent, addedAt: Date())
        for time in [Double.nan, .infinity, -1, 36_000_000] {
            let result = await StudyFrameCapture.jpeg(movie: movie, root: root, time: time, crop: .full, geometry: geometry)
            XCTAssertNil(result)
        }
        let fallback = await StudyFrameCapture.jpeg(movie: movie, root: root, time: 1, crop: .full, geometry: geometry)
        let data = try XCTUnwrap(fallback)
        let jpeg = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(jpeg, 0, nil))
        XCTAssertGreaterThan(min(image.width, image.height), 1)
        XCTAssertLessThanOrEqual(max(image.width, image.height), 1280)
    }

    @MainActor func testDeferredSentenceAudioFromLinkedSampleAfterLookupClosed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try XCTUnwrap(Bundle.main.url(forResource: "Seiun Sample", withExtension: "mp4"))
        let source = root.appendingPathComponent("Linked.mp4")
        try FileManager.default.copyItem(at: sample, to: source)
        let movie = LocalMovie(id: try ContentHash.movie(at: source), title: "Sample",
                               bookmark: try MediaImporter.bookmark(for: source), addedAt: Date())
        // Discover the language track without starting a playback session.
        let library = VLCLibrary(options: ["--quiet", "--aout=adummy,none", "--no-metadata-network-access"])
        defer { withExtendedLifetime(library) {} }
        let parser = VLCMediaParser(library: library, timeout: 5000)
        defer { withExtendedLifetime(parser) {} }
        let probe = try XCTUnwrap(VLCMedia(url: source))
        XCTAssertEqual(parser.queue(probe, options: VLCMediaParsingOptions(rawValue: 1)), 0)
        for _ in 0..<550 {
            if probe.parsedStatus != .none && probe.parsedStatus != .pending { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let track = try XCTUnwrap(VideoSentenceTrack(tracks: probe.audioTracks, index: 0))
        let saved = try JSONDecoder().decode(VideoSentenceTrack.self, from: JSONEncoder().encode(track))
        XCTAssertEqual(saved, track)
        let cue = SubtitleCue(start: 4.72, end: 6.69, text: "これは短いテスト動画です。")
        let clip = try XCTUnwrap(SentenceAudioClip(videoCue: cue, delay: 0.25, duration: nil))
        XCTAssertEqual(clip.range.start.seconds, 4.47, accuracy: 0.001)
        let bytes = await clip.record(movie: movie, root: root, track: saved)
        let path = root.appendingPathComponent("Card.m4a")
        try XCTUnwrap(bytes).write(to: path)
        let file = try AVAudioFile(forReading: path)
        XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 2.97, accuracy: 0.04)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096))
        var peak: Float = 0
        while file.framePosition < file.length {
            try file.read(into: buffer)
            if buffer.frameLength == 0 { break }
            let channel = try XCTUnwrap(buffer.floatChannelData)[0]
            for index in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channel[index])) }
        }
        XCTAssertGreaterThan(peak, 0.001, "A silent placeholder is not the saved sentence audio")
    }
}
#endif
