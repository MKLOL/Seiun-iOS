import AVFoundation
import SwiftUI
import XCTest
import UIKit
import WebKit
import ViewerCore
import VLCKit
@testable import Sui_Manga

nonisolated final class VideoPlaybackTests: XCTestCase {
    private static let subtitles = """
    1
    00:00:00,200 --> 00:00:02,800
    猫が好きです。

    2
    00:00:03,400 --> 00:00:05,600
    － 学校(がっこう)へ行く
    """

    func testTranslationButtonTracksWidestCueWithoutShrinkingShortLinesTwice() {
        let short = CGRect(x: 0, y: 0, width: 105, height: 66)
        for width: CGFloat in [264, 320, 375, 720, 1200] {
            let original = VideoCaptionLayout(width: width, boxes: [short], translated: false)
            XCTAssertEqual(original.captionOffset, 0)
            XCTAssertEqual(original.viewportWidth, min(1100, width))
            let single = VideoCaptionLayout(width: width, boxes: [short], translated: true)
            XCTAssertEqual(single.captionOffset, 0)
            XCTAssertEqual(single.buttonOffset, short.width / 2 + 8 + 22)
            let wrapped = CGRect(x: 0, y: 74, width: min(width - 52, 1100), height: 320)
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

    @MainActor func testVideoPausesWhenHeadphonesAreRemovedAndResumesOnlyAfterAnInterruptionThatStoppedIt() async throws {
        let (playback, _, _) = try await playing(seconds: 60)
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
        let (playback, _, _) = try await playing(seconds: 6)
        try await Self.wait(15, "the end") { !playback.intendsToPlay }
        XCTAssertNil(playback.error)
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

    /// After the app was left, VLC now and then stops the paused preview by itself. That is not the end of the movie.
    @MainActor func testPlayKeepsThePlaceWhenThePausedPreviewStopsByItself() async throws {
        let (playback, _, _) = try await playing(seconds: 60)
        playback.seek(20)
        try await Self.wait(15, "the chosen place") { playback.isPlaying && playback.time > 20.3 && playback.time < 30 }
        playback.suspendForBackground()
        let place = playback.time
        playback.restoreAfterBackground()
        try await Self.wait(15, "the paused preview") { playback.player.state == .paused && playback.hasVideo }
        playback.player.stop()
        try await Self.wait(15, "the preview to stop") { !playback.hasVideo }
        XCTAssertEqual(playback.time, place)
        playback.play()
        try await Self.wait(15, "playback to start") { playback.isPlaying && playback.time > 0.3 }
        XCTAssertGreaterThan(playback.time, place - 1)
    }

    /// VLC can leave the old player in `stopping` for good. Opening again must not wait for it for ever.
    @MainActor func testPlayStartsWhenTheOldPlayerNeverReportsThatItStopped() async throws {
        let (playback, _, _) = try await playing(seconds: 60)
        playback.suspendForBackground()
        playback.restoreAfterBackground()
        try await Self.wait(15, "the paused preview") { playback.player.state == .paused }
        let old = playback.player
        object_setClass(old, StuckPlayer.self)
        defer { object_setClass(old, VLCMediaPlayer.self) }
        playback.play()
        try await Self.wait(10, "playback to start") { playback.isPlaying && playback.time > 0.3 }
        XCTAssertFalse(playback.player === old)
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
        playback.play()
        try await Self.wait(10, "the file to be reported missing again") { playback.error != nil }
        XCTAssertFalse(playback.intendsToPlay)

        try FileManager.default.moveItem(at: aside, to: copy)
        playback.play()
        XCTAssertNil(playback.error)
        try await Self.wait(20, "playback to continue from its place") { playback.isPlaying && playback.time > 3.2 }
        XCTAssertLessThan(playback.time, 5)
        XCTAssertNil(playback.error)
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
        await library.importURLs([english, video, japanese], openForPlayback: true, translation: english)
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

    /// A generated clip in a library of its own, already playing in a visible surface.
    @MainActor private func playing(seconds: Int, storage: VideoStorage = .copy) async throws -> (playback: VideoPlaybackController, movie: LocalMovie, library: VideoLibraryStore) {
        let folder = try Self.folder()
        let video = folder.appendingPathComponent("Clip.mp4")
        try await VideoTestClip.write(to: video, seconds: seconds)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "video-tests-\(UUID().uuidString)"))
        let library = VideoLibraryStore(directory: folder.appendingPathComponent("Library"), defaults: defaults)
        let added = await library.importURLs([video], storage: storage)
        let movie = try XCTUnwrap(added)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = VLCVideoContainer(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(surface)
        let playback = VideoPlaybackController()
        addTeardownBlock { @MainActor in
            playback.close()
            surface.removeFromSuperview()
            try? FileManager.default.removeItem(at: folder)
        }
        playback.draw(in: surface)
        playback.open(movie, store: library)
        try await Self.wait(20, "playback to start") { playback.isPlaying && playback.time > 0.2 }
        return (playback, movie, library)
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

/// What VLC sometimes does by itself: a player that was stopped and never says so.
private nonisolated final class StuckPlayer: VLCMediaPlayer, @unchecked Sendable {
    override var state: VLCMediaPlayerState { .stopping }
}

/// A library account held in memory. Like the sync server, it reports each body's SHA-256.
private actor MemoryVideoKV: HttpSyncKvTransport {
    private(set) var bodies: [String: Data] = [:]
    private var etags: [String: String] = [:]
    private var offline = false
    private var slow = false
    private var delayNextWrite = false
    private(set) var readCount = 0
    private(set) var writeCount = 0
    func setOffline(_ value: Bool) { offline = value }
    func slowList() { slow = true }
    func slowWrite() { delayNextWrite = true }
    private let keepsBodies: Bool
    init(keepsBodies: Bool = true) { self.keepsBodies = keepsBodies }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        if offline { throw URLError(.notConnectedToInternet) }
        writeCount += 1
        if delayNextWrite {
            delayNextWrite = false
            try await Task.sleep(for: .milliseconds(150))
        }
        let etag = "sha256:" + ContentHash.data(body)
        etags[key] = etag
        if keepsBodies { bodies[key] = body }
        return .init(key: key, lastModified: "", etag: etag, size: body.count)
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL))
    }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        readCount += 1
        return bodies[key].map { .init(body: $0, contentType: "", lastModified: "", etag: "sha256:" + ContentHash.data($0)) }
    }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? {
        guard let body = bodies[key] else { return nil }
        try body.write(to: targetURL)
        return .init(contentType: "", lastModified: "", etag: "sha256:" + ContentHash.data(body))
    }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList {
        if slow { await Task { try? await Task.sleep(for: .milliseconds(600)) }.value }
        return .init(keys: etags.filter { $0.key.hasPrefix(prefix ?? "") }
            .map { .init(key: $0.key, lastModified: "", etag: $0.value, size: bodies[$0.key]?.count) })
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
