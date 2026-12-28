// SPDX-License-Identifier: GPL-3.0-or-later
#if targetEnvironment(simulator)
import XCTest
import UIKit
import AVFoundation
import ViewerCore
import VLCKit
@testable import Sui_Manga

nonisolated final class LocalVideoInteractionTests: XCTestCase {
    func testSentenceAudioOnlyIncludesTheSelectedPodcastLine() async throws {
        XCTAssertNil(SentenceAudioClip(start: .nan, end: 1))
        XCTAssertNil(SentenceAudioClip(start: 1, end: .infinity))
        XCTAssertNil(SentenceAudioClip(start: -4, end: -1))
        XCTAssertNil(SentenceAudioClip(start: 1, end: 1))
        XCTAssertNil(SentenceAudioClip(start: 10, end: 12, duration: 9))
        XCTAssertEqual(SentenceAudioClip(start: 5, end: 12, duration: 6)?.range.duration.seconds, 1)
        XCTAssertEqual(SentenceAudioClip(start: -0.1, end: 1)?.range.duration.seconds, 1)
        XCTAssertEqual(SentenceAudioClip(start: 2, end: 4_000)?.range.duration.seconds, 30)

        // Four seconds with a tone only in the third second. A zero-based cut
        // or an export of the whole recording must fail the assertions below.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Speech.wav")
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
            let output = try AVAudioFile(forWriting: source, settings: format.settings)
            let data = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64_000))
            data.frameLength = data.frameCapacity
            let samples = try XCTUnwrap(data.floatChannelData?[0])
            for i in 0..<64_000 {
                samples[i] = (32_000..<48_000).contains(i) ? Float(sin(Double(i) * .pi / 16)) * 0.5 : 0
            }
            try output.write(from: data)
        }
        let clip = try XCTUnwrap(SentenceAudioClip(start: 1.5, end: 3.5))
        let bytes = await clip.record(recording: source)
        let file = folder.appendingPathComponent("Card.m4a")
        try XCTUnwrap(bytes).write(to: file)
        let audio = try AVAudioFile(forReading: file)
        XCTAssertEqual(Double(audio.length) / audio.fileFormat.sampleRate, 2, accuracy: 0.15)
        let result = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)))
        try audio.read(into: result)
        let samples = try XCTUnwrap(result.floatChannelData?[0])
        func peak(_ second: Double) -> Float {
            let rate = audio.processingFormat.sampleRate
            let start = Int(second * rate), end = min(Int(result.frameLength), Int((second + 0.1) * rate))
            guard end > start else { return .nan }
            return (start..<end).reduce(0) { max($0, abs(samples[$1])) }
        }
        XCTAssertLessThan(peak(0.15), 0.01)
        XCTAssertGreaterThan(peak(0.95), 0.2)
        XCTAssertLessThan(peak(1.8), 0.01)
    }

    func testResumeKeepsThePresentedTimeThroughShortDecoderCorrections() {
        for (paused, firstSample) in [(0.91, 0.819), (0.717, 0.615), (1.04, 0.787)] {
            XCTAssertEqual(VideoOutputProgress.continuousTime(firstSample, after: paused), paused)
            XCTAssertEqual(VideoOutputProgress.continuousTime(paused + 0.1, after: paused), paused + 0.1)
        }
        XCTAssertEqual(VideoOutputProgress.continuousTime(2, after: 34), 2)
    }

    /// Include the sample when available. TEST_RUNNER_HOSHI_VIDEO_PLAYBACK_DIRECTORY adds
    /// local, seekable clips with sound. Only copies inside the test directory are imported.
    @MainActor func testImportedVideosResumeAfterPausedSeeksAndRateChanges() async throws {
        var sources: [URL] = []
        if ProcessInfo.processInfo.environment["SEIUN_EXTERNAL_CLIPS_ONLY"] != "1",
           let sample = Bundle.main.url(forResource: "Seiun Sample", withExtension: "mp4") {
            sources.append(sample)
        }
        if let path = ProcessInfo.processInfo.environment["HOSHI_VIDEO_PLAYBACK_DIRECTORY"], !path.isEmpty {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            ) else { return XCTFail("Could not read the requested local video directory.") }
            let clips = entries.filter {
                VideoOpenedFile.isVideo($0) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            guard !clips.isEmpty else { return XCTFail("The requested video directory contained no movies.") }
            sources += clips
        }
        try XCTSkipIf(sources.isEmpty, "No sample or local video fixtures in this build.")
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        for (index, source) in sources.enumerated() {
            let asset = "Video \(index + 1) (\(source.pathExtension.lowercased()))"
            do {
                try await exercise(source, asset: asset, in: window)
            } catch is PlaybackFailure {
                // The failing phase was recorded. Still exercise the remaining formats.
                continue
            }
        }
    }

    private struct PlaybackFailure: Error {}

    @MainActor private func exercise(_ source: URL, asset: String, in window: UIWindow) async throws {
        let files = FileManager.default
        let suite = "local-video-tests-\(UUID().uuidString)"
        let root = files.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            try? files.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        // The normal importer probes neighbours for subtitles. Isolate the video so unrelated
        // files are never opened and an import error cannot contain the original filename.
        let staged = root.appendingPathComponent("Fixture").appendingPathExtension(source.pathExtension)
        do {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            try files.copyItem(at: source, to: staged)
        } catch { return XCTFail("\(asset) could not be staged in a temporary directory.") }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let library = VideoLibraryStore(directory: root.appendingPathComponent("Library"), defaults: defaults)
        guard let movie = await library.importURLs([staged]), library.error == nil, !movie.isExternal else {
            return XCTFail("\(asset) could not be imported as a local copy.")
        }
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }
        let playback = VideoPlaybackController()
        playback.draw(in: surface)
        playback.open(movie, store: library)
        defer { playback.close() }

        func wait(_ phase: String, seconds: Double = 8, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !condition() {
                guard playback.error == nil, ContinuousClock.now < deadline else {
                    XCTFail("\(asset) failed during \(phase). State \(playback.player.state.rawValue), time \(playback.time)/\(playback.duration), displayed \(playback.displayedPictures), played \(playback.playedAudioBuffers)")
                    throw PlaybackFailure()
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await wait("starting picture and sound", seconds: 15) {
            playback.isPlaying && playback.hasVideo && playback.videoSize != .zero && playback.player.isSeekable
                && playback.duration > 0 && playback.time > 0.3 && playback.displayedPictures >= 3
                && playback.playedAudioBuffers >= 3 && playback.audioChoices.contains(where: \.selected)
        }
        let size = playback.videoSize
        let session = playback.playbackSessionID
        let duration = playback.duration
        print("\(asset) size=\(size) duration=\(duration) tracks=\(playback.audioChoices.count)")

        func requireOutput(_ phase: String, from position: Double, rate: Double) async throws {
            let frames = playback.displayedPictures
            let buffers = playback.playedAudioBuffers
            try await wait(phase) {
                playback.isPlaying && playback.hasVideo && playback.time > position + 0.35
                    && playback.displayedPictures >= frames + 5 && playback.playedAudioBuffers >= buffers + 5
                    && abs(playback.player.rate - Float(rate)) < 0.02
            }
            XCTAssertLessThan(playback.time, position + 2, "\(asset) overshot \(phase)")
            XCTAssertEqual(playback.playbackSessionID, session, asset)
            XCTAssertTrue(playback.player.drawable as? UIView === surface, asset)
            XCTAssertEqual(playback.videoSize, size, asset)
            XCTAssertTrue(playback.error == nil, asset)
            print("\(asset) \(phase) time=\(playback.time) displayed=\(playback.displayedPictures) played=\(playback.playedAudioBuffers)")
        }

        // Exercise a normal play/pause without seeking. A stale interpolated
        // clock on the first live tick must not rewind the paused subtitle.
        playback.toggle()
        try await wait("ordinary pause") { playback.player.state == .paused }
        let pausedTime = playback.time
        // Mine with a different time range from the paused picture. A second
        // decoder must leave the live player, selected track and clock alone.
        let audioChoice = try XCTUnwrap(playback.audioChoices.first(where: \.selected)?.id)
        let clip = try XCTUnwrap(SentenceAudioClip(start: duration * 0.25, end: duration * 0.25 + 1.5))
        let bytes = await clip.record(movie: movie, root: library.root, selection: audioChoice)
        let cardFile = root.appendingPathComponent("Card.m4a")
        try XCTUnwrap(bytes, asset).write(to: cardFile)
        let sound = try AVAudioFile(forReading: cardFile)
        XCTAssertEqual(Double(sound.length) / sound.fileFormat.sampleRate, 1.5, accuracy: 0.15, asset)
        XCTAssertEqual(playback.player.state, .paused, asset)
        XCTAssertEqual(playback.time, pausedTime, accuracy: 0.05, asset)
        XCTAssertEqual(playback.audioChoices.first(where: \.selected)?.id, audioChoice, asset)
        XCTAssertEqual(playback.playbackSessionID, session, asset)

        let pausedFrames = playback.displayedPictures
        let pausedBuffers = playback.playedAudioBuffers
        playback.toggle()
        var previous = pausedTime
        try await wait("resume without a seek") {
            XCTAssertGreaterThanOrEqual(playback.time, previous, "\(asset) moved backwards on resume")
            previous = playback.time
            return playback.isPlaying && playback.time > pausedTime + 0.35
                && playback.displayedPictures >= pausedFrames + 3 && playback.playedAudioBuffers >= pausedBuffers + 3
        }
        XCTAssertEqual(playback.playbackSessionID, session, asset)

        // Model two consecutive cards. Saving or cancelling the draft may return to
        // the app before UIKit has delivered the completion of the URL request.
        let surfaceID = playback.videoSurfaceID
        for card in 1...2 {
            let resume = try XCTUnwrap(VideoPopupResume(pausing: playback))
            try await wait("lookup pause") { playback.player.state == .paused }
            let place = playback.time
            let opened = await playback.openAnkiMobile {
                if card == 2 { playback.restoreAfterBackground() } // transient prompt
                playback.suspendForBackground()
                XCTAssertNil(playback.pollingInterval)
                XCTAssertFalse(LongFormAudioCoordinator.shared.isActive)
                if card == 1 { playback.restoreAfterBackground() }
                return true
            }
            XCTAssertTrue(opened)
            if card == 2 { playback.restoreAfterBackground() }
            XCTAssertFalse(playback.isOpening)
            XCTAssertFalse(playback.intendsToPlay)
            XCTAssertEqual(playback.time, place)
            XCTAssertEqual(playback.videoSurfaceID, surfaceID, asset)
            XCTAssertEqual(playback.playbackSessionID, session, asset)
            XCTAssertEqual(playback.audioChoices.first(where: \.selected)?.id, audioChoice, asset)
            resume.resume(playback)
            try await requireOutput("Anki return \(card)", from: place, rate: 1)
        }

        // Leave room to resume even on a six-second clip. Verify VLC's own timestamp,
        // since seek() immediately sets the scrubber to the requested position.
        for (phase, target, rate) in [("forward", duration * 0.55, 0.75), ("backward", duration * 0.15, 1.25)] {
            XCTAssertTrue(playback.intendsToPlay)
            playback.toggle()
            try await wait("pause before \(phase) seek") { playback.player.state == .paused }
            playback.seek(target)
            try await wait("\(phase) seek to \(target)") {
                let decodedTime = Double(playback.player.time.intValue) / 1000
                return playback.player.state == .paused && abs(decodedTime - target) < 0.8
                    && abs(playback.time - target) < 0.8
            }
            playback.setSpeed(rate)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(playback.intendsToPlay, "\(asset) resumed while seeking")
            XCTAssertEqual(playback.player.state, .paused, asset)
            XCTAssertEqual(playback.time, target, accuracy: 0.8, asset)
            playback.toggle()
            try await requireOutput("\(phase) seek at \(rate)x", from: target, rate: rate)
        }

        if let alternate = playback.audioChoices.first(where: { !$0.selected }) {
            playback.setSpeed(1)
            playback.setAudioTrack(alternate.id)
            try await wait("switching audio tracks") {
                playback.audioChoices.filter(\.selected).map(\.id) == [alternate.id]
            }
            XCTAssertEqual(library.state(for: movie).audioTrack.value, String(alternate.id), asset)
            try await requireOutput("alternate audio", from: playback.time, rate: 1)
        }
    }
}
#endif
