//
//  VideoUITestFixture.swift
//  Hoshi Reader
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#if DEBUG
import SwiftUI
import CHoshiDicts
import CxxStdlib

/// Opt-in synthetic content for UI automation. A throwaway library holding one generated clip
/// with two subtitle lines, and a dictionary that knows one word.
struct VideoUITestFixture: View {
    @State private var library: VideoLibraryStore?
    @State private var playback = VideoPlaybackController()
    @State private var failure: String?

    private static let subtitles = """
    1
    00:00:00,300 --> 00:00:50,000
    本を読みます。

    2
    00:00:52,000 --> 00:00:58,000
    日本語を勉強します。
    """

    var body: some View {
        Group {
            if let library {
                VideoLibraryView(library: library, playback: playback, makeLookup: Self.lookup)
            } else if let failure {
                Text(failure).accessibilityIdentifier("video-fixture-failure")
            } else {
                ProgressView("Preparing video")
            }
        }
        .task { await prepare() }
    }

    private func prepare() async {
        guard library == nil else { return }
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("video-ui-fixture", isDirectory: true)
            try? FileManager.default.removeItem(at: root)
            let source = root.appendingPathComponent("Source", isDirectory: true)
            let store = root.appendingPathComponent("Library", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
            let video = source.appendingPathComponent("Test Clip.mp4"), subtitle = source.appendingPathComponent("Test Clip.srt")
            // "1920x1080" and the like: the picture's shape for this run.
            let size = (HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_SIZE"] ?? "").split(separator: "x").compactMap { Int($0) }
            let seconds = Int(HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_SECONDS"] ?? "") ?? 60
            if size.count == 2 { try await VideoTestClip.write(to: video, seconds: seconds, width: size[0], height: size[1]) }
            else { try await VideoTestClip.write(to: video, seconds: seconds) }
            try Self.subtitles.write(to: subtitle, atomically: true, encoding: .utf8)
            let suite = "video-ui-fixture"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            let prepared = VideoLibraryStore(directory: store, defaults: UserDefaults(suiteName: suite) ?? .standard)
            await prepared.importURLs([video, subtitle])
            if let error = prepared.error { failure = error } else { library = prepared }
        } catch { failure = error.localizedDescription }
    }

    private static func lookup() -> PodcastTranscriptLookup {
        PodcastTranscriptLookup { query, _, _ in
            guard query.hasPrefix("本") else { return LookupSnapshot(results: [], styles: [:]) }
            var result = LookupResult()
            result.matched = std.string("本"); result.term.expression = std.string("本"); result.term.reading = std.string("ほん")
            return LookupSnapshot(results: [result], styles: [:])
        }
    }
}
#endif
