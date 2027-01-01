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
#if targetEnvironment(simulator)
import ViewerCore
#endif

/// A throwaway video library with a small deterministic dictionary. The default clip is
/// generated. The opt-in sample uses the same installation path as the reader's Video tab.
struct VideoUITestFixture: View {
    @Environment(\.scenePhase) private var phase
    @State private var draft: String?
    @State private var library: VideoLibraryStore?
    // Match VideoLibraryView's controller so reporting captures the actual video plane.
    @State private var playback = VideoPlaybackController.shared
    @State private var failure: String?

    #if SEIUN_MAC_BUILD && targetEnvironment(simulator)
    @Environment(UserConfig.self) private var config
    @State private var showingStudy = false
    #endif
    #if targetEnvironment(simulator)
    private var studyFixture: Bool { HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_SAVED_STUDY"] == "1" }
    #endif

    private static let introCaptions = """
    1
    00:00:01,000 --> 00:00:08,000
    ♪～

    2
    00:01:25,000 --> 00:01:31,000
    ～♪

    3
    00:01:31,000 --> 00:01:44,000
    おはよう。

    4
    00:03:00,000 --> 00:03:04,000
    また明日。
    """

    private static let subtitles = """
    1
    00:00:00,300 --> 00:00:50,000
    本を読みます。

    2
    00:00:52,000 --> 00:00:58,000
    日本語を勉強します。
    """

    /// Reuse the same timing for the Japanese and translated sidecars. The player
    /// opens the third cue for these tests, so the fourth must stay out of Recents.
    private static func historySRT(english: Bool, liveStudy: Bool) -> String {
        let arrival = """
        The train is here.
        | Word | Reading | Romaji | Meaning |
        |---|---|---|---|
        | 電車 | でんしゃ | densha | train, especially a local electric train |
        | が | が | ga | subject |
        | 来た | きた | kita | arrived, the past tense of 来る |
        が marks the subject.
        """
        let lines = [
            ("00:00:00,100 --> 00:00:03,000", "電車が来た。", arrival),
            ("00:00:03,000 --> 00:00:08,000", "切符がある。", "I have my ticket."),
            ("00:00:08,000 --> 00:00:12,000", liveStudy ? "猫がいる。" : "出発の時間だ。",
             liveStudy ? "There is a cat." : "Time to leave."),
            ("00:00:12,000 --> 00:00:15,000", "私も 本を読み続けていたら\n駅に着いた。", "I kept reading until we reached the station.")
        ]
        return lines.enumerated().map { index, line in
            "\(index + 1)\n\(line.0)\n\(english ? line.2 : line.1)"
        }.joined(separator: "\n\n")
    }

    var body: some View {
        Group {
            if let library {
                #if SEIUN_MAC_BUILD && targetEnvironment(simulator)
                if showingStudy {
                    VideoTranslationWindow(playback: playback, library: library, config: config)
                } else {
                    shelf(library)
                        .safeAreaInset(edge: .bottom) {
                            // iPhone simulators cannot request a second scene. Mount the same
                            // window content with the same library after the shelf interaction.
                            if studyFixture { Button("Show study window") { showingStudy = true } }
                        }
                }
                #else
                shelf(library)
                #endif
            } else if let failure {
                Text(failure).accessibilityIdentifier("video-fixture-failure")
            } else {
                ProgressView("Preparing video")
            }
        }
        // Use the real popup, media preparation and URL builder. Only substitute the
        // external app. Home/activate drives the actual background and return events.
        .environment(\.openAnkiMobileURL, { url in
            guard let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  fields.contains(where: { $0.name == "fldPicture" && $0.value?.hasSuffix(".jpg") == true }),
                  let success = fields.first(where: { $0.name == "x-success" })?.value,
                  let callback = URLComponents(string: success)?.queryItems,
                  let id = callback.first(where: { $0.name == "draft" })?.value else { return false }
            draft = id
            return true
        })
        .overlay(alignment: .topLeading) {
            if draft != nil { Text("Anki prepared").accessibilityIdentifier("video-test-anki-switch") }
        }
        .onChange(of: phase) { _, phase in
            guard phase == .active, let draft else { return }
            self.draft = nil
            NotificationCenter.default.post(name: AnkiManager.mobileDraftSaved, object: draft)
        }
        .task { await prepare() }
    }

    private func shelf(_ store: VideoLibraryStore) -> some View {
        VideoLibraryView(library: store, playback: playback, makeLookup: Self.lookup)
    }

    #if targetEnvironment(simulator)
    private func prepareSavedStudy(source: URL, store: URL) throws {
        let dictionary = try UITestLookupDictionary.install(in: source)
        LookupEngine.shared.buildQuery(termPaths: [dictionary], freqPaths: [], pitchPaths: [])
        let prepared = VideoLibraryStore(directory: store)
        let track = try JSONDecoder().decode(VideoSentenceTrack.self, from: Data(#"{"index":0,"count":1,"codec":0}"#.utf8))
        func line(_ text: String, _ translation: String, _ start: Double) -> StudySubtitle {
            StudySubtitle(movieID: "fixture", title: "Study clip", fingerprint: "ja",
                cue: SubtitleCue(start: start, end: start + 2, text: text),
                markdown: translation, delay: 0, duration: 12, audioTrack: track,
                geometry: StudyFrameGeometry(VideoDisplayGeometry(pixels: .zero)), crop: .full)
        }
        prepared.studyMarks.toggleLesson(line("猫", "Kitten\n\n| Word | Reading | Meaning |\n|---|---|---|\n| **猫** | ねこ | Kitten |\n| 鳥 | とり | Bird |", 1))
        prepared.studyMarks.enqueue(StudyWordMatch(expression: "犬", reading: "いぬ", matched: "犬", offset: 0),
                                    for: line("犬", "Puppy", 5))
        library = prepared
    }
    #endif

    private func prepare() async {
        guard library == nil else { return }
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("video-ui-fixture", isDirectory: true)
            try? FileManager.default.removeItem(at: root)
            let source = root.appendingPathComponent("Source", isDirectory: true)
            let store = root.appendingPathComponent("Library", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
            #if targetEnvironment(simulator)
            if studyFixture {
                try prepareSavedStudy(source: source, store: store)
                return
            }
            #endif
            if HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_SAMPLE"] == "1" {
                let prepared = VideoLibraryStore(directory: store)
                await prepared.addWelcomeIfNeeded(BundledMedia.samples.video)
                guard prepared.movies.count == 1 else {
                    failure = "The bundled sample video and its two subtitle files could not be installed."
                    return
                }
                library = prepared
                return
            }
            if let selection = HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_FILES"] {
                let paths = try JSONDecoder().decode([String].self, from: Data(selection.utf8))
                let prepared = VideoLibraryStore(directory: store)
                await prepared.importURLs(paths.map { URL(fileURLWithPath: $0) }, openForPlayback: true)
                if let error = prepared.error { failure = error } else { library = prepared }
                return
            }
            let translationMode = HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_TRANSLATIONS"]
            let liveStudy = translationMode == "liveStudy"
            let history = translationMode == "history" || liveStudy
            let intro = translationMode == "intro"
            let realClip = history || intro ? HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_HISTORY_FILE"]
                .map { URL(fileURLWithPath: $0) } : nil
            if HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_ANKI"] == "1" {
                let anki = AnkiManager.shared
                let model = AnkiNoteType(name: "Fixture", fields: ["Expression", "Sentence", "Picture", "SentenceAudio"])
                anki.useAnkiConnect = false
                anki.selectedDeck = "Fixture"
                anki.selectedNoteType = model.name
                anki.availableNoteTypes = [model]
                anki.fieldMappings = AnkiFieldMapper.automaticMappings(model.name, fields: model.fields)
                anki.savedWords = []
                anki.allowDupes = false
            }
            #if targetEnvironment(simulator)
            if liveStudy {
                let dictionary = try UITestLookupDictionary.install(in: source)
                LookupEngine.shared.buildQuery(termPaths: [dictionary], freqPaths: [], pitchPaths: [])
            }
            #endif
            let stem = HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_SHOW"] == "1"
                ? "Test Series S01E01" : "Test Clip"
            let video = source.appendingPathComponent(stem).appendingPathExtension(realClip?.pathExtension ?? "mp4")
            let subtitle = source.appendingPathComponent(stem + ".srt")
            // "1920x1080" and the like: the picture's shape for this run.
            let size = (HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_SIZE"] ?? "").split(separator: "x").compactMap { Int($0) }
            let seconds = Int(HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_SECONDS"] ?? "") ?? 60
            if let realClip { try FileManager.default.copyItem(at: realClip, to: video) }
            else if intro { try await VideoTestClip.write(to: video, seconds: 200, framesPerSecond: 6) }
            else if size.count == 2 { try await VideoTestClip.write(to: video, seconds: seconds, width: size[0], height: size[1]) }
            else { try await VideoTestClip.write(to: video, seconds: seconds) }
            if HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_SYNC_URL"] != nil {
                // Use a valid 4 MiB MP4 free-space box so a background URLSession
                // delivers intermediate progress even for the tiny synthetic clip.
                let file = try FileHandle(forWritingTo: video)
                defer { try? file.close() }
                try file.seekToEnd()
                try file.write(contentsOf: Data([0, 0x40, 0, 0]) + Data("free".utf8))
                try file.write(contentsOf: Data(count: 4 * 1_024 * 1_024 - 8))
            }
            let overlap = translationMode == "overlap"
            let second = "\n\n2\n00:00:00,400 --> 00:00:50,000\n"
            let captions = intro ? Self.introCaptions : overlap
                ? "1\n00:00:00,300 --> 00:00:50,000\n本を読みます。" + second + String(repeating: "学校の図書館で日本語を勉強します。", count: 5)
                : (history ? Self.historySRT(english: false, liveStudy: liveStudy) : Self.subtitles)
            try captions.write(to: subtitle, atomically: true, encoding: .utf8)
            let suite = "video-ui-fixture"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            let prepared = VideoLibraryStore(directory: store, defaults: UserDefaults(suiteName: suite) ?? .standard)
            var files = [video, subtitle]
            if translationMode == "1" || overlap || history {
                let translation = source.appendingPathComponent(stem + ".translated.srt")
                let text = history ? Self.historySRT(english: true, liveStudy: liveStudy) : "1\n00:00:00,300 --> 00:00:50,000\nI read a book."
                    + (overlap ? second + "I study Japanese in the school library." : "")
                try text.write(to: translation, atomically: true, encoding: .utf8)
                files.append(translation)
            }
            await prepared.importURLs(files, openForPlayback: files.count == 3 || intro)
            if let error = prepared.error { failure = error } else { library = prepared }
        } catch { failure = error.localizedDescription }
    }

    /// Writes a clip into `folder` for a test to hand to the app the way Files would. The name
    /// appears only once the file is whole. Opening it can start the app again with the same
    /// environment, so a clip that is already there is left alone. On an iPad the test can stall for
    /// a minute at a time waiting for animations, so the clip outlasts the whole test; few pictures
    /// a second keep it quick to write.
    static func writeClipToOpen(in folder: String) {
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        let partial = directory.appendingPathComponent("partial.mp4"), finished = directory.appendingPathComponent("Opened Clip.mp4")
        guard !FileManager.default.fileExists(atPath: finished.path) else { return }
        Task {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: partial)
                try await VideoTestClip.write(to: partial, seconds: 600, framesPerSecond: 6)
                try FileManager.default.moveItem(at: partial, to: finished)
            } catch { assertionFailure("Could not write the clip to open: \(error)") }
        }
    }

    private static func lookup() -> PodcastTranscriptLookup {
        let words = HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO_SAMPLE"] == "1"
            ? [("日本語", "にほんご"), ("浸かれる", "つかれる"), ("星雲", "せいうん")]
            : [("本", "ほん")]
        return PodcastTranscriptLookup { query, _, _ in
            guard let (word, reading) = words.first(where: { query.hasPrefix($0.0) }) else {
                return LookupSnapshot(results: [], styles: [:])
            }
            var result = LookupResult()
            result.matched = std.string(word); result.term.expression = std.string(word); result.term.reading = std.string(reading)
            return LookupSnapshot(results: [result], styles: [:])
        }
    }
}
#endif
