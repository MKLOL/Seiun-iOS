// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import UIKit
import AVFoundation
import ViewerCore
import VLCKit
@testable import Sui_Manga

nonisolated final class LocalVideoInteractionTests: XCTestCase {
    #if targetEnvironment(simulator)
    @MainActor func testMeasureSentenceTiming() async throws {
        guard let output = ProcessInfo.processInfo.environment["SEIUN_AUDIO_RESULTS"] else {
            throw XCTSkip("Set SEIUN_AUDIO_RESULTS to run the waveform comparison.")
        }
        let results = URL(fileURLWithPath: output, isDirectory: true)
        let manifest = results.deletingLastPathComponent().appendingPathComponent("manifest.tsv")
        let cases = try String(contentsOf: manifest, encoding: .utf8).split(separator: "\n")
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        XCTAssertFalse(cases.isEmpty)
        let library = VLCLibrary(options: ["--quiet", "--no-metadata-network-access"])
        defer { withExtendedLifetime(library) {} }
        let parser = VLCMediaParser(library: library, timeout: 3000)
        for (index, row) in cases.enumerated() {
            let values = row.components(separatedBy: "\t")
            guard values.count == 5, !values[0].isEmpty, !values[0].contains("/"),
                  let stream = Int(values[2]), let start = Double(values[3]), let end = Double(values[4]) else {
                return XCTFail("Malformed timing case")
            }
            // Exercise both subtitle delay signs and the real half-second margins.
            let delay = index.isMultiple(of: 2) ? 0.35 : -0.25
            let cue = SubtitleCue(start: start + 0.5 - delay, end: end - 0.5 - delay, text: "駅")
            let clip = try XCTUnwrap(SentenceAudioClip(videoCue: cue, delay: delay, duration: nil))
            XCTAssertEqual(clip.range.start.seconds, start, accuracy: 0.0001)
            XCTAssertEqual(clip.range.end.seconds, end, accuracy: 0.0001)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let media = folder.appendingPathComponent("Media")
            try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let source = URL(fileURLWithPath: values[1])
            let local = media.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: local)
            let movie = LocalMovie(id: try ContentHash.movie(at: local), title: "Timing", bookmark: Data(),
                                   localVideoFile: local.lastPathComponent, addedAt: Date())
            // A cold simulator can time out the initial VLC metadata probe.
            // Only retry discovery. Each audio export below gets a single attempt.
            var selectedTrack: VideoSentenceTrack?
            for _ in 0..<3 {
                let probe = try XCTUnwrap(VLCMedia(url: local))
                XCTAssertEqual(parser.queue(probe, options: VLCMediaParsingOptions(rawValue: 1)), 0)
                for _ in 0..<350 {
                    if probe.parsedStatus != .none && probe.parsedStatus != .pending { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                selectedTrack = VideoSentenceTrack(tracks: probe.audioTracks, index: stream)
                if selectedTrack != nil { break }
            }
            guard let track = selectedTrack else { XCTFail("Cannot read track for \(values[0])"); continue }
            if values[0] == "mkv48000-long" {
                // Stop a live decoder and immediately retry on the same source.
                let pending = Task { await clip.record(movie: movie, root: folder, track: track) }
                for _ in 0..<500 {
                    if VideoSentenceDecoder.busy { break }
                    try await Task.sleep(for: .milliseconds(2))
                }
                XCTAssertTrue(VideoSentenceDecoder.busy)
                pending.cancel()
                let cancelled = await pending.value
                XCTAssertNil(cancelled)
                XCTAssertFalse(VideoSentenceDecoder.busy)
            }
            let bytes = await clip.record(movie: movie, root: folder, track: track)
            guard let bytes else { XCTFail("No sentence for \(values[0])"); continue }
            let url = folder.appendingPathComponent("Card.m4a")
            try bytes.write(to: url)
            let audio = try AVAudioFile(forReading: url)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)))
            try audio.read(into: buffer)
            XCTAssertEqual(Double(buffer.frameLength) / audio.processingFormat.sampleRate, end - start, accuracy: 0.03)
            var settings = audio.processingFormat.settings
            settings[AVLinearPCMIsNonInterleaved] = false
            let target = results.appendingPathComponent(values[0] + ".wav")
            let wav = try AVAudioFile(forWriting: target, settings: settings)
            try wav.write(from: buffer)
        }
    }
    #endif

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
        // Two cards saved in quick succession both get their sentence from VLC's only decoder.
        let cards = [folder.appendingPathComponent("First.m4a"), folder.appendingPathComponent("Second.m4a")]
        async let first: Void = VideoSentenceDecoder.extract(source, clip: clip, selection: nil, lookaheadBlocks: 0, to: cards[0])
        async let second: Void = VideoSentenceDecoder.extract(source, clip: clip, selection: nil, lookaheadBlocks: 0, to: cards[1])
        _ = try await (first, second)
        for card in cards {
            let audio = try AVAudioFile(forReading: card)
            XCTAssertEqual(Double(audio.length) / audio.fileFormat.sampleRate, 2, accuracy: 0.15)
        }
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

        // Transcript end may include silence beyond the end of the recording.
        let last = try XCTUnwrap(SentenceAudioClip(start: 2.5, end: 4.2))
        let finalBytes = await last.record(recording: source)
        let endFile = folder.appendingPathComponent("Final.m4a")
        try XCTUnwrap(finalBytes).write(to: endFile)
        let final = try AVAudioFile(forReading: endFile)
        XCTAssertEqual(Double(final.length) / final.fileFormat.sampleRate, 1.5, accuracy: 0.03)
    }

    func testResumeKeepsThePresentedTimeThroughShortDecoderCorrections() {
        for (paused, firstSample) in [(0.91, 0.819), (0.717, 0.615), (1.04, 0.787)] {
            XCTAssertEqual(VideoOutputProgress.continuousTime(firstSample, after: paused), paused)
            XCTAssertEqual(VideoOutputProgress.continuousTime(paused + 0.1, after: paused), paused + 0.1)
        }
        XCTAssertEqual(VideoOutputProgress.continuousTime(2, after: 34), 2)
    }

    func testTimestampGapFollowsLiveOutputButCannotAdvanceAcrossPausesOrStalls() {
        for speed in [0.75, 1.0, 1.25] {
            var clock = VideoOutputClock()
            var time = 3.828
            func tick(_ now: Double, _ frames: Int, _ buffers: Int, raw: Double = 3.828) {
                time = clock.position(raw, after: time, rate: speed, duration: 16,
                                      frames: frames, buffers: buffers, at: now)
            }
            for i in 0...18 {
                tick(Double(i) / 10, i + 1, i + 1)
                XCTAssertEqual(time, 3.828 + Double(i) * 0.1 * speed, accuracy: 0.001)
            }
            let paused = time
            clock.interrupt()
            tick(1.88, 20, 20)
            tick(2, 20, 25)
            tick(2.1, 20, 25)
            XCTAssertEqual(time, paused)
            tick(2.18, 26, 25)
            XCTAssertEqual(time, paused + 0.3 * speed, accuracy: 0.001)
            let last = time
            tick(2.29, 27, 25)
            tick(5.0, 50, 60)
            XCTAssertEqual(time, last, "Never credit a long gap or a single moving stream")
            clock.interrupt()
            tick(5.08, 51, 61, raw: 3.928)
            XCTAssertEqual(time, last, "A delayed but newer decoder sample cannot rewind live subtitles")
            tick(5.1, 51, 61, raw: last + 0.1)
            XCTAssertEqual(time, last + 0.1)
            tick(5.2, 53, 65, raw: 1.4)
            XCTAssertEqual(time, 1.4, "A new timestamp after a backward seek must win")
        }
        var clock = VideoOutputClock()
        var time = 10.0
        for step in 1...70 {
            time = clock.position(10, after: time, rate: 1, duration: 16,
                                  frames: step, buffers: step, at: Double(step) * 0.1)
        }
        XCTAssertEqual(time, 12.5, accuracy: 0.001, "Never extrapolate indefinitely")
    }

    /// Include the sample when available. TEST_RUNNER_HOSHI_VIDEO_PLAYBACK_DIRECTORY adds
    /// local, seekable clips with sound. Only copies inside the test directory are imported.
    @MainActor func testImportedVideosResumeAfterPausedSeeksAndRateChanges() async throws {
        var sources: [URL] = []
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["SEIUN_EXTERNAL_CLIPS_ONLY"] != "1",
           let sample = Bundle.main.url(forResource: "Seiun Sample", withExtension: "mp4") {
            sources.append(sample)
        }
        if let path = ProcessInfo.processInfo.environment["HOSHI_VIDEO_PLAYBACK_DIRECTORY"], !path.isEmpty {
            sources += try testClips(in: URL(fileURLWithPath: path, isDirectory: true))
        }
        try XCTSkipIf(sources.isEmpty, "No sample or local video fixtures in this build.")
        #else
        // A host path is meaningless on a phone. Only use purpose-staged footage
        // inside the disposable QA app, never a personal library or the tutorial.
        try XCTSkipUnless(HoshiAutomation.isDeviceAcceptance &&
            Bundle.main.bundleIdentifier == "com.ristache.seiun.qa.Hoshi-Reader")
        sources = try testClips(in: URL.cachesDirectory.appending(path: "SeiunTestClips"))
        let expected = try XCTUnwrap(ProcessInfo.processInfo.environment["SEIUN_EXPECTED_CLIPS"].flatMap(Int.init))
        XCTAssertEqual(sources.count, expected, "Incomplete transfer of test footage")
        #endif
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

    private func testClips(in directory: URL) throws -> [URL] {
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        let clips = entries.filter {
            VideoOpenedFile.isVideo($0) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(clips.isEmpty, "The requested test directory contained no movies.")
        return clips
    }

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
        let subtitles = staged.deletingPathExtension().appendingPathExtension("srt")
        try "1\n00:00:00,000 --> 00:00:05,900\n今日は晴れです。\n".write(to: subtitles, atomically: true, encoding: .utf8)
        guard let movie = await library.importURLs([staged, subtitles]), library.error == nil, !movie.isExternal else {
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
            var firstOutput: TimeInterval?
            try await wait(phase) {
                XCTAssertFalse(playback.isOpening, "\(asset) reopened during \(phase)")
                let live = playback.displayedPictures >= frames + 5 && playback.playedAudioBuffers >= buffers + 5
                if live && firstOutput == nil { firstOutput = ProcessInfo.processInfo.systemUptime }
                return playback.isPlaying && playback.hasVideo && playback.time > position + 0.35
                    && live && abs(playback.player.rate - Float(rate)) < 0.02
            }
            if let firstOutput {
                let lag = ProcessInfo.processInfo.systemUptime - firstOutput
                XCTAssertLessThan(lag, 1.1, "\(asset) clock stuck for \(lag)s with live outputs during \(phase)")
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
        // Exercise the exact snapshot path used by the card, including rejecting
        // an invalidated lookup while the same paused frame is still on screen.
        let cue = try XCTUnwrap(playback.displayedCues.first, asset)
        var selected = true
        let context = VideoMiningContext(cue: cue, playback: playback, translation: "It's sunny today.",
                                         remainsSelected: { selected })
        let draft = await context.prepare(includePicture: true)
        let fields = try XCTUnwrap(draft, asset)
        XCTAssertEqual(fields.sentence, "今日は晴れです。", asset)
        XCTAssertEqual(fields.translation, "It's sunny today.", asset)
        let jpeg = try XCTUnwrap(fields.picture, asset)
        XCTAssertTrue(jpeg.starts(with: [0xff, 0xd8]), asset)
        let still = try XCTUnwrap(UIImage(data: jpeg)?.cgImage, asset)
        XCTAssertGreaterThan(min(still.width, still.height), 1, asset)
        XCTAssertLessThanOrEqual(max(still.width, still.height), 1280, asset)
        selected = false
        let stale = await context.prepare(includePicture: true)
        XCTAssertNil(stale, "An old lookup should never attach the current picture")
        // Mine with a different time range from the paused picture. A second
        // decoder must leave the live player, selected track and clock alone.
        let audioChoice = try XCTUnwrap(playback.audioChoices.first(where: \.selected)?.id)
        let clip = try XCTUnwrap(SentenceAudioClip(start: duration * 0.25, end: duration * 0.25 + 1.5))
        let track = try XCTUnwrap(VideoSentenceTrack(player: playback.player))
        XCTAssertEqual(track.index, audioChoice)
        let bytes = await clip.record(movie: movie, root: library.root, track: track)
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
            XCTAssertEqual(playback.audioChoices.filter(\.selected).map(\.id), [alternate.id])
            XCTAssertEqual(playback.studyAudioTrack?.index, alternate.id)
            try await wait("VLC switching audio tracks") {
                VideoSentenceTrack(player: playback.player)?.index == alternate.id
            }
            XCTAssertEqual(library.state(for: movie).audioTrack.value, String(alternate.id), asset)
            try await requireOutput("alternate audio", from: playback.time, rate: 1)
        }

        // Reproduce three different sequences from an actual study session. The
        // clock alone cannot tell us whether the decoder is still producing output.
        #if !targetEnvironment(simulator)
        XCTAssertGreaterThanOrEqual(duration, 14.95, "Use at least 15 seconds of footage for the device checks.")
        XCTAssertGreaterThan(duration - playback.time, 7, "The device checks require all six study cycles.")
        #endif
        if duration >= 12, duration - playback.time > 7 {
            playback.setSpeed(1)
            let decoder = playback.player
            for (step, delay) in [80, 150, 350, 500, 1200, 80].enumerated() {
                var resume: VideoPopupResume?
                switch step % 3 {
                case 0:
                    playback.toggle()
                case 1:
                    playback.toggle()
                    for _ in 0..<8 { XCTAssertNil(VideoPopupResume(pausing: playback), asset) }
                default:
                    resume = try XCTUnwrap(VideoPopupResume(pausing: playback))
                }
                let stopped = playback.time
                try await wait("study pause") { playback.player.state == .paused }
                try await Task.sleep(for: .milliseconds(delay))
                XCTAssertEqual(playback.time, stopped, accuracy: 0.1, asset)
                XCTAssertFalse(playback.intendsToPlay, asset)
                if let resume { resume.resume(playback) } else { playback.toggle() }
                XCTAssertFalse(playback.isOpening, asset)
                try await requireOutput("study cycle \(step + 1)", from: stopped, rate: 1)
                XCTAssertTrue(playback.player === decoder, asset)
                XCTAssertEqual(playback.videoSurfaceID, surfaceID, asset)
            }
            // Let the source timestamp catch up after the last quick pause.
            // Reject drift, backward jumps and scrubber-only progress.
            if duration - playback.time > 4 {
                let start = playback.time
                let frames = playback.displayedPictures, buffers = playback.playedAudioBuffers
                var last = start
                try await wait("sustained playback after study", seconds: 5) {
                    XCTAssertGreaterThanOrEqual(playback.time, last, asset)
                    last = playback.time
                    return playback.time >= start + 2.5 && playback.displayedPictures > frames + 10
                        && playback.playedAudioBuffers > buffers + 10
                        && abs(Double(playback.player.time.intValue) / 1000 - playback.time) < 0.3
                }
                XCTAssertTrue(playback.player === decoder, asset)
                XCTAssertEqual(playback.playbackSessionID, session, asset)
            }
        }
    }
}
