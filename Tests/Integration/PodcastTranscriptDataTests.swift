import AVFAudio
import XCTest
import ViewerCore
@testable import Sui_Manga

nonisolated final class PodcastTranscriptDataTests: XCTestCase {
    private let id = String(repeating: "a", count: 64)
    private let account = String(repeating: "b", count: 64)
    private let other = String(repeating: "c", count: 64)
    private func document(_ episode: String? = nil, lines: [PodcastTranscriptLine]? = nil) -> PodcastTranscript {
        PodcastTranscript(episode: episode ?? id, duration: 20, lines: lines ?? [
            PodcastTranscriptLine(start: 1, end: 3, text: "こんにちは。", english: "Hello."),
            PodcastTranscriptLine(start: 5, end: 9, text: "元気ですか。", english: nil),
        ])
    }
    private func data(_ value: PodcastTranscript) throws -> Data { try PodcastRules.encoder().encode(value) }
    private func episode() -> PodcastEpisode {
        PodcastEpisode(id: id, title: "Original", publishedAt: "2026-09-30", status: "ready", show: "show", transcript: true)
    }

    func testCatalogueFlagsDefaultForOlderServersAndDecodeCurrentContract() throws {
        let old = Data("{\"id\":\"\(id)\",\"title\":\"Old\",\"published_at\":\"2026-09-30\",\"status\":\"ready\"}".utf8)
        let oldEpisode = try PodcastRules.decoder().decode(PodcastEpisode.self, from: old)
        XCTAssertFalse(oldEpisode.transcript); XCTAssertFalse(oldEpisode.uploaded)
        var current = episode(); current.uploaded = true
        let decoded = try PodcastRules.decoder().decode(PodcastEpisode.self, from: PodcastRules.encoder().encode(current))
        XCTAssertTrue(decoded.transcript); XCTAssertTrue(decoded.uploaded)
    }
    func testSpeechSpellingRequiresTheAppContext() {
        func recognise(_ text: String) -> String {
            let tokens = text.enumerated().map { index, c in
                TimedSpeechToken(text: String(c), start: Double(index) / 10, end: Double(index + 1) / 10)
            }
            return SpeechLineSegmenter.lines(from: tokens).map(\.text).joined()
        }
        let heard = "日本語にどっぷり疲れるアプリ声運へようこそ。"
        let intended = "日本語にどっぷり浸かれるアプリ「星雲」へようこそ。"
        XCTAssertEqual(recognise(heard), intended)
        XCTAssertEqual(recognise(intended), intended)
        XCTAssertEqual(recognise("アプリ「セイウン」を使う。"), "アプリ「星雲」を使う。")
        XCTAssertEqual(recognise("学習アプリ、せいうんへようこそ。"), "学習アプリ、「星雲」へようこそ。")
        for original in ["アプリ「セイウンの冒険」を紹介します。", "アプリ、せいうんの話。",
                         "青雲高校へようこそ。", "音声運用の手順です。", "アプリ声運用を開始。", "アプリ青雲を開く。",
                         "声運の話です。", "このアプリは目が疲れる。", "日本語にどっぷり疲れる日もある。"] {
            XCTAssertEqual(recognise(original), original)
        }
    }

    func testOnlyTheActualWelcomeRecordingUsesTheNarratorsReadings() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("Seiun Sample.mp3")
        let copy = folder.appendingPathComponent("audio.mp3")
        try Data([1, 2, 3]).write(to: audio)
        try FileManager.default.copyItem(at: audio, to: copy)
        let media = BundledMedia(directory: folder)
        let speech = SpeechTranscription(lines: [.init(start: 1, end: 3, text: "🐧私と日本語"),
                                                 .init(start: 4, end: 6, text: "テスト")], duration: 7)
        let result = await media.applyingNarratorReadings(to: speech, source: copy)
        var expected = speech
        expected.lines[0].readings = [.init(offset: 2, surface: "私", reading: "わたし"),
                                      .init(offset: 4, surface: "日本語", reading: "にほんご")]
        XCTAssertEqual(result.lines, expected.lines)
        try Data([1, 2, 4]).write(to: copy)
        let other = await media.applyingNarratorReadings(to: speech, source: copy)
        XCTAssertEqual(other.lines, speech.lines)
    }

    func testMeasuredSilenceSeparatesMergedSpeechWithoutCuttingWords() throws {
        let tokens = [TimedSpeechToken(text: "始めよう", start: 0, end: 1),
                      TimedSpeechToken(text: "次", start: 1, end: 1.95),
                      TimedSpeechToken(text: "です。", start: 1.95, end: 2.3)]
        XCTAssertEqual(SpeechLineSegmenter.lines(from: tokens).map(\.text), ["始めよう次です。"])
        let lines = SpeechLineSegmenter.lines(from: tokens, pauses: [0.98..<1.8])
        XCTAssertEqual(lines.map(\.text), ["始めよう", "次です。"])
        let next = try XCTUnwrap(lines.last)
        XCTAssertEqual(next.start, 1.74, accuracy: 0.001)
        XCTAssertEqual(next.end, 2.3)
        // A pause starting inside the vowel and a gap extending beyond the token
        // are both insufficient evidence that speech should move.
        for gap in [1.10..<1.8, 1.0..<2.0] {
            XCTAssertEqual(SpeechLineSegmenter.lines(from: tokens, pauses: [gap]),
                           SpeechLineSegmenter.lines(from: tokens))
        }
    }

    func testSpeechSilenceAcrossBuffersIsConsumedOnce() throws {
        for type in [AVAudioCommonFormat.pcmFormatInt16, .pcmFormatFloat32] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: type, sampleRate: 16_000, channels: 1, interleaved: false))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3_200))
            buffer.frameLength = 3_200
            var detector = SpeechSilence()
            func feed(_ audible: Bool) {
                buffer.int16ChannelData?[0].update(repeating: audible ? Int16.min : 0, count: 3_200)
                buffer.floatChannelData?[0].update(repeating: audible ? -0.8 : 0, count: 3_200)
                detector.observe(buffer)
            }
            feed(true)
            feed(false)
            feed(true) // A single 200 ms gap is too short.
            feed(false)
            feed(false)
            feed(true)
            XCTAssertTrue(detector.takePauses(through: 0.8).isEmpty)
            XCTAssertEqual(detector.takePauses(through: 1.0), [0.6..<1.0])
            XCTAssertTrue(detector.takePauses(through: 2.0).isEmpty)
        }
    }

    func testNarratedReadingsSurviveImportAndLeaveOtherWordsAutomatic() throws {
        let opening = PodcastTranscriptLine(start: 0, end: 3, text: "日本語にどっぷり浸かれるアプリ「星雲」へようこそ！",
            readings: [.init(offset: 0, surface: "日本語", reading: "にほんご")])
        let line = PodcastTranscriptLine(start: 4, end: 8, text: "私の話に出てくる単語をタップすると、",
            readings: [.init(offset: 0, surface: "私", reading: "わたし")])
        let imported = try XCTUnwrap(PodcastTranscript.parse(data: data(document(lines: [opening, line])), episodeID: id))
        XCTAssertEqual(imported.lines, [opening, line])
        let ruby = try opening.rubyAnnotations()
        XCTAssertEqual(ruby.first, RubyAnnotation(start: 0, length: 3, reading: "にほんご"))
        XCTAssertTrue(ruby.dropFirst().allSatisfy { $0.start >= 3 })
        XCTAssertTrue(ruby.contains { $0.reading == "せいうん" })
        XCTAssertEqual(try line.rubyAnnotations().first, RubyAnnotation(start: 0, length: 1, reading: "わたし"))
        let ordinary = PodcastTranscriptLine(start: 0, end: 2, text: "私と日本")
        XCTAssertEqual(try ordinary.rubyAnnotations(), try JapaneseFurigana.annotations(for: ordinary.text))
    }

    func testReadingMetadataCannotOverflowOrMoveWordTaps() throws {
        let text = "🐧日本語と本"
        let line = PodcastTranscriptLine(start: 0, end: 3, text: text, readings: [
            .init(offset: .min, surface: "日本語", reading: "だめ"),
            .init(offset: .max, surface: "日本語", reading: "だめ"),
            .init(offset: 1, surface: "日", reading: "だめ"),
            .init(offset: 2, surface: "日本語", reading: "にほんご"),
            .init(offset: 3, surface: "本", reading: "だめ"),
            .init(offset: 6, surface: "猫", reading: "だめ"),
            .init(offset: 6, surface: "本", reading: "<script>"),
            .init(offset: 6, surface: "本", reading: " ")
        ])
        let imported = try XCTUnwrap(PodcastTranscript.parse(data: data(document(lines: [line])), episodeID: id))
        let ruby = try imported.lines[0].rubyAnnotations()
        XCTAssertEqual(ruby, [RubyAnnotation(start: 2, length: 3, reading: "にほんご"),
                              RubyAnnotation(start: 6, length: 1, reading: "ほん")])
    }

    func testTranscriptFiltersUnusableLinesAndPreservesTranslationAndTimings() throws {
        let lines = [PodcastTranscriptLine(start: -1, end: 0, text: "bad"),
                     PodcastTranscriptLine(start: 0, end: 1, text: " \n"),
                     PodcastTranscriptLine(start: 1, end: 3, text: "有効", english: "Valid"),
                     PodcastTranscriptLine(start: 5, end: 4, text: "bad")]
        let value = try XCTUnwrap(PodcastTranscript.parse(data: data(document(lines: lines)), episodeID: id))
        XCTAssertEqual(value.lines.count, 1)
        XCTAssertEqual(value.lines[0].english, "Valid")
        XCTAssertEqual(value.lines[0].start, 1)
    }
    func testWrongEpisodeMalformedEmptyUnsupportedOversizedAndBackwardsTranscriptsFailClosed() throws {
        XCTAssertNil(PodcastTranscript.parse(data: try data(document(other)), episodeID: id))
        XCTAssertNil(PodcastTranscript.parse(data: Data("not json".utf8), episodeID: id))
        XCTAssertNil(PodcastTranscript.parse(data: try data(document(lines: [])), episodeID: id))
        var unsupported = document(); unsupported.version = 2
        XCTAssertNil(PodcastTranscript.parse(data: try data(unsupported), episodeID: id))
        var backwards = document(); backwards.lines.reverse()
        XCTAssertNil(PodcastTranscript.parse(data: try data(backwards), episodeID: id))
        var oversized = document(); oversized.lines[0].text = String(repeating: "x", count: PodcastTranscript.maximumBytes)
        XCTAssertNil(PodcastTranscript.parse(data: try data(oversized), episodeID: id))
        var invalid = document(); invalid.lines = [PodcastTranscriptLine(start: .nan, end: 3, text: "bad")]
        XCTAssertNil(invalid.validated(episodeID: id))
    }
    func testCurrentLineKeepsHighlightDuringGapsAndUsesLastRepeatedStart() {
        var transcript = document()
        XCTAssertNil(transcript.line(at: 0))
        XCTAssertEqual(transcript.line(at: 1), 0)
        XCTAssertEqual(transcript.line(at: 4), 0)
        XCTAssertEqual(transcript.line(at: 5), 1)
        XCTAssertEqual(transcript.line(at: 999), 1)
        XCTAssertNil(transcript.line(at: .infinity))
        transcript.lines.insert(PodcastTranscriptLine(start: 5, end: 5, text: "same"), at: 1)
        XCTAssertEqual(transcript.line(at: 5), 2)
    }
    func testBackgroundTaskDescriptionsKeepLessonAndTranscriptIndependentAcrossRetries() throws {
        let lesson = PodcastDownloadReference(account: account, id: id)
        let transcript = PodcastDownloadReference(account: account, id: id, part: .transcript)
        let original = PodcastDownloadReference(account: account, id: id, part: .original, attempt: 2)
        XCTAssertNotEqual(lesson.key, transcript.key)
        XCTAssertEqual(transcript.key, original.key)
        for value in [lesson, transcript, original, PodcastDownloadReference(account: account, id: id, attempt: 1)] {
            XCTAssertEqual(PodcastDownloadReference(value.description), value)
        }
        XCTAssertNil(PodcastDownloadReference(account + "|../outside"))
        XCTAssertNil(PodcastDownloadReference(account + "|" + id + "|original|3"))
        XCTAssertNil(PodcastDownloadReference(account + "|" + id + "|unknown|0"))
        XCTAssertEqual(PodcastDownloadPart.transcript.maximumBytes, 2 * 1024 * 1024)
        XCTAssertEqual(PodcastDownloadPart.original.suffix, "original")
    }
    func testDownloadValidationHandlesDecodedCompressedJSONAndRefusesTruncationOrWrongAudio() throws {
        let url = URL(string: "https://fixture.test/transcript")!
        let plain = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json", "Content-Length": "100"]))
        XCTAssertNoThrow(try PodcastDownloadPart.transcript.validate(response: plain, fileSize: 100))
        XCTAssertThrowsError(try PodcastDownloadPart.transcript.validate(response: plain, fileSize: 90))
        let gzip = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json", "Content-Length": "100", "Content-Encoding": "gzip"]))
        XCTAssertNoThrow(try PodcastDownloadPart.transcript.validate(response: gzip, fileSize: 300))
        XCTAssertThrowsError(try PodcastDownloadPart.transcript.validate(response: gzip, fileSize: Int64(PodcastTranscript.maximumBytes + 1)))
        XCTAssertThrowsError(try PodcastDownloadPart.original.validate(response: plain, fileSize: 100))
        let audio = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "audio/mpeg", "Content-Length": "100"]))
        XCTAssertNoThrow(try PodcastDownloadPart.original.validate(response: audio, fileSize: 100))
        XCTAssertThrowsError(try PodcastDownloadPart.original.validate(response: audio, fileSize: 0))
    }
    @MainActor func testTranscriptPublishesOnlyAfterOriginalAndCheckpointSurvivesRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let files = PodcastFiles(root: root)
        let staged = root.appendingPathComponent("staged.json")
        try data(document()).write(to: staged)
        try files.stageTranscript(staged, account: account, id: id)
        XCTAssertFalse(files.isTranscriptDownloaded(account: account, id: id))
        XCTAssertNil(files.loadTranscript(account: account, id: id))
        let restarted = PodcastFiles(root: root)
        let audio = root.appendingPathComponent("download.mp3")
        try Data([1, 2, 3]).write(to: audio)
        try restarted.installAudio(audio, account: account, id: id, original: true)
        XCTAssertTrue(restarted.isTranscriptDownloaded(account: account, id: id))
        XCTAssertFalse(restarted.isDownloaded(account: account, id: id), "Original audio must not masquerade as the generated lesson.")
        XCTAssertEqual(restarted.loadTranscript(account: account, id: id), document())
        XCTAssertEqual(try Data(contentsOf: restarted.originalAudio(account: account, id: id)!), Data([1, 2, 3]))
        XCTAssertFalse(restarted.isTranscriptDownloaded(account: other, id: id))
    }
    @MainActor func testInvalidTranscriptNeverPublishesAndOriginalCannotCompleteWithoutCheckpoint() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let files = PodcastFiles(root: root)
        let staged = root.appendingPathComponent("bad.json")
        try data(document(other)).write(to: staged)
        XCTAssertThrowsError(try files.stageTranscript(staged, account: account, id: id))
        let original = root.appendingPathComponent("recording.mp3")
        try Data([1]).write(to: original)
        XCTAssertThrowsError(try files.installAudio(original, account: account, id: id, original: true))
        XCTAssertFalse(files.isTranscriptDownloaded(account: account, id: id))
        XCTAssertNil(files.originalAudio(account: "../escape", id: id))
        XCTAssertNil(files.transcript(account: account, id: "../escape"))
    }
    @MainActor func testOriginalOnlyDownloadRetainsArchivedEpisodeAndIndependentPlaybackPositions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root)
        try files.remember(episode(), account: account, shows: [PodcastShow(id: "show", name: "Offline show")])
        let staged = root.appendingPathComponent("text.json")
        try data(document()).write(to: staged)
        try files.stageTranscript(staged, account: account, id: id)
        let original = root.appendingPathComponent("audio.mp3")
        try Data([9]).write(to: original)
        try files.installAudio(original, account: account, id: id, original: true)
        _ = try files.save(PodcastCatalogue(), account: account)
        let restarted = PodcastFiles(root: root)
        XCTAssertEqual(restarted.load(account).episodes.map(\.id), [id])
        XCTAssertEqual(restarted.load(account).shows.first?.name, "Offline show")
        files.savePosition(12, account: account, id: id)
        files.savePosition(4, account: account, id: id, original: true)
        XCTAssertEqual(restarted.position(account: account, id: id), 12)
        XCTAssertEqual(restarted.position(account: account, id: id, original: true), 4)
        XCTAssertEqual(restarted.position(account: other, id: id, original: true), 0)
        files.prune(except: other)
        XCTAssertFalse(restarted.isTranscriptDownloaded(account: account, id: id))
    }
    @MainActor func testCorruptCompletedTranscriptAllowsRetryAndAtomicReplacementRefreshesAvailability() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root)
        try files.remember(episode(), account: account, shows: [])
        let text = try XCTUnwrap(files.transcript(account: account, id: id))
        try Data([1]).write(to: files.originalAudio(account: account, id: id)!)
        try data(document()).write(to: text, options: .atomic)
        XCTAssertTrue(files.isTranscriptDownloaded(account: account, id: id))
        let oldDate = try text.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        // Preserve length and mtime: the inode changes when a sidecar is atomically replaced.
        let size = try Data(contentsOf: text).count
        try Data(repeating: 32, count: size).write(to: text, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: text.path)
        XCTAssertFalse(files.isTranscriptDownloaded(account: account, id: id))
        XCTAssertNil(files.loadTranscript(account: account, id: id))
        try data(document()).write(to: text, options: .atomic)
        XCTAssertTrue(files.isTranscriptDownloaded(account: account, id: id))
    }
    @MainActor func testStoreKeepsLessonAndTranscriptProgressAndFailuresSeparateAndRejectsOtherAccount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = PodcastFiles(root: root)
        let config = HttpSyncConfig(baseURL: "https://fixture.test", token: "fixture")
        let current = PodcastRules.account(baseURL: config.baseURL, token: config.token)
        files.validatedAccount = current
        let store = PodcastStore(files: files, configuration: { config })
        store.downloadProgress(account: current, id: id, fraction: 0.4)
        store.downloadProgress(account: current, id: id, fraction: 0.7, transcript: true)
        store.downloadProgress(account: other, id: id, fraction: 1, transcript: true)
        XCTAssertEqual(store.downloads[id], 0.4)
        XCTAssertEqual(store.transcriptDownloads[id], 0.7)
        store.downloadFinished(account: current, id: id, failure: "transcript failure", transcript: true)
        XCTAssertEqual(store.downloads[id], 0.4)
        XCTAssertNil(store.transcriptDownloads[id])
        XCTAssertNil(store.downloadErrors[id])
        XCTAssertEqual(store.transcriptDownloadErrors[id], "transcript failure")
    }
}
