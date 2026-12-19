import XCTest
import UIKit
import ViewerCore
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

    /// A new video and its subtitle file, added together, play through VLC inside the app: the
    /// clock runs, the line on screen follows it, a pause holds, a seek lands, and what was set
    /// for the video is still there when the library is read again.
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

        // A standalone translation sidecar must explain that it is not supported yet instead of failing silently.
        let translatedSidecar = source.appendingPathComponent("Matched.translated.srt")
        try Self.subtitles.write(to: translatedSidecar, atomically: true, encoding: .utf8)
        let sidecarResult = await library.importURLs([translatedSidecar], openForPlayback: true)
        XCTAssertNil(sidecarResult)
        XCTAssertNotNil(library.error, "Opening an unsupported standalone translation sidecar should explain why nothing opened.")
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
